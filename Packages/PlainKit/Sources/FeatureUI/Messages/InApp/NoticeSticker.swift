#if os(iOS)
import Metal
import QuartzCore
import Synchronization
import UIKit
import simd

/// What every sticker shares: two pipelines, the grain and the grid. Built off the main thread as
/// the first notice is made ready, kept (under 1 MB), let go on a memory warning.
///
/// `@unchecked Sendable`: `let`s set in `init`; Metal's objects are thread-safe.
nonisolated final class NoticeStickerKit: @unchecked Sendable {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let shade: MTLRenderPipelineState
    let sheet: MTLRenderPipelineState
    let shadeDepth: MTLDepthStencilState
    let sheetDepth: MTLDepthStencilState
    let smooth: MTLSamplerState
    let tiled: MTLSamplerState
    let grain: MTLTexture
    let indices: MTLBuffer
    let indexCount: Int

    init(cacheDirectory: URL?) throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw SplashError(description: "no Metal device")
        }
        self.device = device
        self.queue = queue
        let url = cacheDirectory.map {
            SplashPipelineCache.archiveURL(kind: "sticker", shaderSource: noticeStickerShaderSource, device: device,
                                           sampleCount: SplashKit.sampleCount, directory: $0)
        }
        let archive = url.flatMap { SplashPipelineCache.loadArchive(device: device, url: $0) }
        let library = try device.makeLibrary(source: noticeStickerShaderSource, options: nil)
        let (shade, shadeDesc, shadeHit) = try PaperMetal.pipeline(device: device, library: library, vertex: "shade_vertex", fragment: "shade_fragment", archive: archive,
                                                                  // A sheet rolled over itself casts one shadow, not two.
                                                                  blend: .max)
        let (sheet, sheetDesc, sheetHit) = try PaperMetal.pipeline(device: device, library: library, vertex: "sheet_vertex", fragment: "sheet_fragment", archive: archive)
        self.shade = shade
        self.sheet = sheet
        if !(shadeHit && sheetHit), let url {
            SplashPipelineCache.saveAsync(device: device, descriptors: [shadeDesc, sheetDesc], url: url, kind: "sticker")
        }
        shadeDepth = try PaperMetal.depthState(device: device, .always, write: false)
        sheetDepth = try PaperMetal.depthState(device: device, .lessEqual, write: true)
        smooth = try PaperMetal.sampler(device: device, .linear, .clampToEdge)
        tiled = try PaperMetal.sampler(device: device, .linear, .repeat, mip: .linear)
        let n = NoticeStickerGrain.side
        grain = try NoticeStickerGrain.pixels().withUnsafeBytes {
            try PaperMetal.texture(bytes: $0.baseAddress!, width: n, height: n, bytesPerRow: n * 4, format: .rgba8Unorm,
                                   device: device, queue: queue, mipmapped: true)
        }
        let grid = PaperMetal.gridIndices(columns: NoticeStickerMesh.columns, rows: NoticeStickerMesh.rows)
        guard let buffer = device.makeBuffer(bytes: grid, length: grid.count * MemoryLayout<UInt16>.stride, options: .storageModeShared) else {
            throw SplashError(description: "no index buffer")
        }
        indices = buffer
        indexCount = grid.count
        warmUp()
    }

    /// A pipeline finishes compiling on its first use: here, not in the first frame of a press.
    private func warmUp() {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 16, height: 16, mipmapped: false)
        d.usage = .renderTarget
        d.storageMode = .private
        guard let target = device.makeTexture(descriptor: d), let cb = queue.makeCommandBuffer(),
              let color = PaperMetal.multisampleTarget(device: device, .bgra8Unorm, like: target),
              let depth = PaperMetal.multisampleTarget(device: device, .depth32Float, like: target) else { return }
        let motion = NoticeStickerMotion(area: SIMD2(16, 16), sheet: SIMD2(12, 8), radius: 2, middle: .zero, seed: 1)
        encode(motion.uniforms(.rest, age: 0), picture: grain, old: grain, color: color, depth: depth, into: target, with: cb)
        cb.commit()
        cb.waitUntilCompleted()
    }

    func encode(_ uniforms: NoticeStickerUniforms, picture: MTLTexture, old: MTLTexture, color: MTLTexture, depth: MTLTexture,
                into target: MTLTexture, with cb: MTLCommandBuffer) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].resolveTexture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.colorAttachments[0].storeAction = .multisampleResolve
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.clearDepth = 1
        pass.depthAttachment.storeAction = .dontCare
        guard let enc = cb.makeRenderCommandEncoder(descriptor: pass) else { return }
        var u = uniforms
        let size = MemoryLayout<NoticeStickerUniforms>.stride
        enc.setCullMode(.none)
        enc.setFrontFacing(.clockwise)
        enc.setVertexBytes(&u, length: size, index: 0)
        enc.setFragmentBytes(&u, length: size, index: 0)
        enc.setFragmentSamplerState(smooth, index: 0)
        enc.setFragmentSamplerState(tiled, index: 1)
        enc.setFragmentTexture(picture, index: 0)
        enc.setFragmentTexture(grain, index: 1)
        enc.setFragmentTexture(old, index: 2)
        for (pipeline, state) in [(shade, shadeDepth), (sheet, sheetDepth)] {
            enc.setRenderPipelineState(pipeline)
            enc.setDepthStencilState(state)
            enc.drawIndexedPrimitives(type: .triangle, indexCount: indexCount, indexType: .uint16, indexBuffer: indices, indexBufferOffset: 0)
        }
        enc.endEncoding()
    }

    private struct Shared { var kit: NoticeStickerKit?; var isBuilding = false; var waiting: [Once] = [] }
    /// Held only to look and to put it there, never while it is built: the main thread looks too.
    private static let shared = Mutex(Shared())

    /// Nil until it has been built: a notice never waits for it.
    static var ready: NoticeStickerKit? { shared.withLock { $0.kit } }

    /// Let go when the phone is short of memory; what shows keeps its own.
    @MainActor private static var isWatchingMemory = false
    @MainActor private static func watchMemory() {
        guard !isWatchingMemory else { return }
        isWatchingMemory = true
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil) { _ in
            shared.withLock { $0.kit = nil }
        }
    }

    /// Built, or `limit` seconds over, whichever is first; a build under way carries on for the next.
    static func load(within limit: TimeInterval) async {
        guard ready == nil else { return }
        await watchMemory()
        await withCheckedContinuation { (waiting: CheckedContinuation<Void, Never>) in
            let done = Once(waiting)
            DispatchQueue.global().asyncAfter(deadline: .now() + limit) { done.resume() }
            let builds = shared.withLock {
                $0.waiting.append(done)
                defer { $0.isBuilding = true }
                return !$0.isBuilding
            }
            guard builds else { return }
            DispatchQueue.global(qos: .userInitiated).async {
                let kit = ready ?? (try? NoticeStickerKit(cacheDirectory: SplashDiskCache.directory()))
                let waiting = shared.withLock {
                    let waiting = $0.waiting
                    $0 = Shared(kit: kit)
                    return waiting
                }
                for one in waiting { one.resume() }
            }
        }
    }
}

/// Resumes a wait once, whoever comes first.
nonisolated final class Once: Sendable {
    private let waiting: Mutex<CheckedContinuation<Void, Never>?>
    init(_ waiting: CheckedContinuation<Void, Never>) { self.waiting = Mutex(waiting) }
    func resume() { waiting.withLock { $0.take() }?.resume() }
}

/// The words and the picture on their paper: drawn once, read by every frame.
nonisolated struct NoticeStickerPicture: @unchecked Sendable {
    let texture: MTLTexture
    let size: SIMD2<Float>

    /// How wide the uncut white runs round the paper (points).
    static let border: CGFloat = 4

    /// `outlined`: a dark line along its cut.
    /// `ink`: the words and the picture alone, premultiplied BGRA. Alpha comes out as how bare the
    /// paper is there, so the shader ages paper and never words.
    init?(ink: Data, width: Int, height: Int, bytesPerRow: Int, scale: CGFloat, radius: CGFloat, paper: SIMD3<Float>,
          outlined: Bool = false, kit: NoticeStickerKit) {
        var out = [UInt8](repeating: 0, count: width * height * 4)
        let half = SIMD2(Float(width), Float(height)) / 2, border = Float(Self.border * scale), r = Float((radius - Self.border) * scale), line = 1.25 * Float(scale)
        ink.withUnsafeBytes { (ink: UnsafeRawBufferPointer) in
            for y in 0..<height {
                for x in 0..<width {
                    let i = y * bytesPerRow + x * 4, j = (y * width + x) * 4
                    let q = abs(SIMD2(Float(x) + 0.5, Float(y) + 0.5) - half) - (half - border) + r
                    let out_ = simd_length(simd_max(q, SIMD2<Float>(0, 0))) + min(max(q.x, q.y), 0) - r
                    let onPaper = min(max(0.5 - out_, 0), 1), bare = 1 - Float(ink[i + 3]) / 255
                    var ground = SIMD3<Float>(repeating: 1) * (1 - onPaper) + paper * onPaper
                    // Increase Contrast: the cut has a line of its own, whatever the page.
                    if outlined, out_ > border - line { ground = SIMD3(0.16, 0.2, 0.23) }
                    out[j] = UInt8(min(Float(ink[i]) + ground.z * bare * 255, 255))
                    out[j + 1] = UInt8(min(Float(ink[i + 1]) + ground.y * bare * 255, 255))
                    out[j + 2] = UInt8(min(Float(ink[i + 2]) + ground.x * bare * 255, 255))
                    out[j + 3] = UInt8(bare * 255)
                }
            }
        }
        guard let texture = try? out.withUnsafeBytes({
            try PaperMetal.texture(bytes: $0.baseAddress!, width: width, height: height, bytesPerRow: width * 4, device: kit.device, queue: kit.queue)
        }) else { return nil }
        self.texture = texture
        size = SIMD2(Float(CGFloat(width) / scale), Float(CGFloat(height) / scale))
    }
}

/// Draws one sticker from its own thread. Its display link runs only while something moves:
/// between two gives of its age the link is paused, and a timer wakes it for the next.
///
/// `@unchecked Sendable`: what the main thread sets is behind `state`; the link, the timer and the
/// targets belong to the render thread.
nonisolated final class NoticeStickerRenderer: NSObject, CAMetalDisplayLinkDelegate, @unchecked Sendable {
    private enum Mode {
        case waiting, pressing(Double?), resting
        case peeling(SIMD2<Float>)
        case thrown(SIMD2<Float>, Float, Double?)
        case falling(Double?)
        case gone
    }

    private struct State {
        var motion: NoticeStickerMotion
        var mode = Mode.waiting
        var picture: NoticeStickerPicture
        var old: NoticeStickerPicture
        var changed = -1.0
        /// The time it has aged, and since when the clock runs (nil: a finger holds it).
        var aged = 0.0
        var since: Double?
        var travel: Float = 0
        /// Caught as it came: the way and since when, and how far its arrival was.
        var caught: (way: SIMD2<Float>, at: Double, from: Double)?
        /// When its peel starts from flat with the finger already ahead.
        var catchesUp: Double?
        /// Let go below the threshold: back down from here, since then.
        var back: (from: Float, at: Double)?
        var touch: SIMD2<Float> = .zero
        /// The finger's give: where it was heading from, since when, toward 0 or 1.
        var give: (from: Float, at: Double, to: Float) = (0, 0, 0)
        var needsDraw = true
        /// Under Reduce Motion it lies as it was put.
        var ages = true

        func age(at time: Double) -> Double { aged + (ages ? since.map { max(time - $0, 0) } ?? 0 : 0) }
        func pressed(at time: Double) -> Float {
            let t = Float(min(max((time - give.at) / 0.12, 0), 1))
            return give.from + (give.to - give.from) * t * (2 - t)
        }
    }

    /// The words cross over in this long.
    private static let crossing = 0.2
    /// Caught on its way in, it is flat in this long, and its edge at the finger in as long again.
    private static let catching = 0.07
    /// The sheet lies down again in this long.
    private static let returning = 0.22
    /// How far a finger's push gives: a sheet on a wall has nowhere to go but its own thickness.
    private static let deep: Float = 1.1

    /// Made, sized and let go on the main thread only: a layer changed anywhere else commits there,
    /// and a commit lays out every window. The render thread asks for drawables, draws and presents.
    /// Nil once that thread is done.
    private(set) var layer: CAMetalLayer? = CAMetalLayer()
    private let kit: NoticeStickerKit
    private let whole: Double
    private let state: Mutex<State>
    private let loop = Mutex<CFRunLoop?>(nil)
    private let wanted = Atomic(true)
    private let drawing = NSLock()
    private var link: CAMetalDisplayLink?
    private var timer: CFRunLoopTimer?
    private var color: MTLTexture?
    private var depth: MTLTexture?
    /// The render thread: the press began, at this moment of the host clock.
    private let onPress: @Sendable (Double) -> Void
    /// Main thread: it is out of sight.
    private let onGone: @MainActor @Sendable () -> Void
    #if DEBUG
    let probe = NoticeStickerProbe()
    #endif

    init(kit: NoticeStickerKit, motion: NoticeStickerMotion, picture: NoticeStickerPicture, stays: Double,
         onPress: @escaping @Sendable (Double) -> Void,
         onGone: @escaping @MainActor @Sendable () -> Void) {
        self.kit = kit
        whole = stays
        state = Mutex(State(motion: motion, picture: picture, old: picture))
        self.onPress = onPress
        self.onGone = onGone
        super.init()
        layer?.device = kit.device
        layer?.pixelFormat = .bgra8Unorm
        layer?.colorspace = SplashColor.space
        layer?.isOpaque = false
        layer?.framebufferOnly = true
        layer?.maximumDrawableCount = 2
    }

    /// Once its layer has its size and its place.
    func start() {
        let thread = Thread { [self] in run() }
        thread.name = "PlainNoticeSticker"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    // MARK: From the main thread

    private func change(_ body: (inout State) -> Void) {
        state.withLock {
            body(&$0)
            $0.needsDraw = true
        }
        wake()
    }

    func press() { change { $0.mode = .pressing(nil) } }
    func lay() {
        change {
            $0.ages = false
            $0.mode = .resting
        }
    }

    func show(_ picture: NoticeStickerPicture, motion: NoticeStickerMotion) {
        change {
            $0.old = $0.picture
            $0.picture = picture
            $0.motion = motion
            $0.changed = CACurrentMediaTime()
        }
    }

    /// A finger is on it at `point` (from its middle), or none.
    func touch(_ point: SIMD2<Float>?) {
        let now = CACurrentMediaTime()
        change {
            if let point {
                $0.touch = point
                if $0.give.to == 0 { $0.give = ($0.pressed(at: now), now, 1) }
                $0.aged = $0.age(at: now)
                $0.since = nil
            } else {
                $0.give = ($0.pressed(at: now), now, 0)
                if case .resting = $0.mode, $0.since == nil { $0.since = now }
            }
        }
    }

    func peel(_ direction: SIMD2<Float>, travel: Float) {
        change {
            switch $0.mode {
            case .resting:
                $0.mode = .peeling(direction)
                $0.catchesUp = CACurrentMediaTime()
            case .peeling: $0.mode = .peeling(direction)
            case let .pressing(start):
                // It is down in a moment, and its edge goes to the finger.
                let now = CACurrentMediaTime()
                $0.caught = (direction, $0.caught?.at ?? now, $0.caught?.from ?? start.map { now - $0 } ?? 0)
            default: return
            }
            $0.travel = travel
            $0.back = nil
        }
    }

    func layDown() {
        change {
            $0.caught = nil
            guard case .peeling = $0.mode else { return }
            $0.back = ($0.travel, CACurrentMediaTime())
        }
    }

    func throwAway(_ direction: SIMD2<Float>, speed: Float) { change { $0.mode = .thrown(direction, max(speed, 700), nil) } }
    func fall() { change { $0.mode = .falling(nil) } }

    /// Nothing is drawn once this returns (the app leaving the front, the card gone).
    func stop() {
        wanted.store(false, ordering: .relaxed)
        drawing.lock()
        drawing.unlock()
        loop.withLock { loop in
            guard let loop else { return }
            CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { CFRunLoopStop(loop) }
            CFRunLoopWakeUp(loop)
        }
    }

    // MARK: The render thread

    private func wake() {
        loop.withLock { loop in
            guard let loop else { return }
            CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { [self] in link?.isPaused = false }
            CFRunLoopWakeUp(loop)
        }
    }

    private func makeLink() {
        guard let layer else { return }
        let link = CAMetalDisplayLink(metalLayer: layer)
        link.preferredFrameLatency = 1
        link.delegate = self
        link.add(to: .current, forMode: .default)
        self.link = link
    }

    private func run() {
        RunLoop.current.add(NSMachPort(), forMode: .default)
        autoreleasepool { makeLink() }
        loop.withLock { $0 = CFRunLoopGetCurrent() }
        while wanted.load(ordering: .relaxed) { _ = RunLoop.current.run(mode: .default, before: .distantFuture) }
        loop.withLock { $0 = nil }
        if let timer { CFRunLoopTimerInvalidate(timer) }
        autoreleasepool {
            link?.invalidate()
            link = nil
        }
        color = nil
        depth = nil
        // This thread may hold the renderer last, and a layer let go off the main thread commits there.
        DispatchQueue.main.async { [self] in layer = nil }
    }

    private func sleep(until time: Double?) {
        link?.isPaused = true
        if let timer { CFRunLoopTimerInvalidate(timer) }
        timer = nil
        guard let time else { return }
        let fire = CFAbsoluteTimeGetCurrent() + max(time - CACurrentMediaTime(), 0)
        timer = CFRunLoopTimerCreateWithHandler(nil, fire, 0, 0, 0) { [weak self] _ in self?.link?.isPaused = false }
        CFRunLoopAddTimer(CFRunLoopGetCurrent(), timer, .defaultMode)
    }

    /// `@unchecked Sendable`: Metal's textures are thread-safe; the rest are values.
    private struct Frame: @unchecked Sendable {
        var uniforms: NoticeStickerUniforms
        var picture: MTLTexture
        var old: MTLTexture
        var isFast = true
        var began = false
        var isLast = false
        var name = "rest"
    }

    /// The next frame, or how long there is none.
    /// `pixels`: what it is drawn on, which a change of the layer reaches a frame or two late.
    private func frame(at time: Double, pixels: SIMD2<Float>) -> (Frame?, sleepUntil: Double?) {
        state.withLock { s in
            var travel = s.travel, frame: Frame
            func made(_ phase: NoticeStickerMotion.Phase, _ name: String, fast: Bool = true) -> Frame {
                let crossing = Float(min(max((time - s.changed) / Self.crossing, 0), 1)), give = s.pressed(at: time)
                var u = s.motion.uniforms(phase, age: s.motion.age(at: s.age(at: time), of: whole),
                                          touch: SIMD3(s.touch, Self.deep * give), travel: travel)
                u.bend.w = 1 - crossing
                u.made.z = u.sheet.y * Float(s.old.texture.height) / Float(max(s.picture.texture.height, 1))
                return Frame(uniforms: u, picture: s.picture.texture, old: s.old.texture, isFast: fast, name: name)
            }
            switch s.mode {
            case .waiting, .gone:
                return (nil, nil)
            case let .pressing(start):
                // Starts with the first frame that can show it: a late one skips nothing.
                let from = start ?? time
                s.mode = .pressing(from)
                var t = (time - from) / NoticeStickerMotion.slower
                if let caught = s.caught {
                    t = caught.from + (NoticeStickerMotion.stuck - caught.from) * min(max(time - caught.at, 0) / Self.catching, 1)
                    if t >= NoticeStickerMotion.stuck {
                        s.mode = .peeling(caught.way)
                        s.catchesUp = time
                        s.caught = nil
                    }
                } else if t >= NoticeStickerMotion.stuck {
                    s.mode = .resting
                    if s.since == nil, s.give.to == 0 { s.since = time }
                }
                frame = made(.press(t), "press")
                frame.began = start == nil
            case .resting:
                let age = s.age(at: time), next = s.since == nil || !s.ages ? nil : s.motion.nextChange(after: age, of: whole)
                let isMoving = next == age || time - s.changed < Self.crossing + 0.02 || time - s.give.at < 0.14
                if !isMoving, !s.needsDraw { return (nil, next.map { time + $0 - age }) }
                frame = made(.rest, "age", fast: time - s.give.at < 0.14)
            case let .peeling(direction):
                if let back = s.back {
                    let t = Float(min(max((time - back.at) / Self.returning, 0), 1))
                    travel = back.from * (1 - t) * (1 - t)
                    s.travel = travel
                    if t >= 1 {
                        s.back = nil
                        s.mode = .resting
                        if s.give.to == 0, s.since == nil { s.since = time }
                    }
                } else if let since = s.catchesUp {
                    let x = Float(min(max((time - since) / Self.catching, 0), 1))
                    travel *= x * (2 - x)
                    if x >= 1 { s.catchesUp = nil }
                } else if !s.needsDraw, time - s.give.at > 0.14 {
                    return (nil, nil)
                }
                frame = made(.peel(direction), "peel")
            case let .thrown(direction, speed, start):
                let from = start ?? time
                s.mode = .thrown(direction, speed, from)
                frame = made(.thrown(direction, speed: speed, time - from), "throw")
                if time - from >= NoticeStickerMotion.thrownTime { s.mode = .gone; frame.isLast = true }
            case let .falling(start):
                let from = start ?? time
                s.mode = .falling(from)
                s.motion.fit(SIMD2(s.motion.area.x, pixels.y * s.motion.area.x / pixels.x))
                frame = made(.fall(time - from), "fall")
                if time - from >= s.motion.fallTime { s.mode = .gone; frame.isLast = true }
            }
            s.needsDraw = false
            return (frame, nil)
        }
    }

    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        drawing.lock()
        defer { drawing.unlock() }
        guard wanted.load(ordering: .relaxed) else { return }
        let time = update.targetPresentationTimestamp
        let target = update.drawable.texture
        let (next, until) = frame(at: time, pixels: SIMD2(Float(target.width), Float(target.height)))
        guard let frame = next else { return sleep(until: until) }
        // A give of its age is slow enough for 30 frames a second.
        let rate = frame.isFast ? CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120) : CAFrameRateRange(minimum: 24, maximum: 40, preferred: 30)
        if link.preferredFrameRateRange != rate { link.preferredFrameRateRange = rate }
        let start = CACurrentMediaTime()
        if color?.width != target.width || color?.height != target.height {
            color = PaperMetal.multisampleTarget(device: kit.device, .bgra8Unorm, like: target)
            depth = PaperMetal.multisampleTarget(device: kit.device, .depth32Float, like: target)
        }
        guard let color, let depth, let cb = kit.queue.makeCommandBuffer() else { return }
        kit.encode(frame.uniforms, picture: frame.picture, old: frame.old, color: color, depth: depth, into: target, with: cb)
        #if DEBUG
        probe.note(frame.name, at: time, cpu: CACurrentMediaTime() - start, cb)
        #endif
        cb.present(update.drawable)
        cb.commit()
        if frame.began { onPress(time) }
        if frame.isLast { DispatchQueue.main.async { [onGone] in MainActor.assumeIsolated { onGone() } } }
    }
}

#if DEBUG
/// Frame times by phase, printed as a sticker goes (`-PlainStickerProbe`).
nonisolated final class NoticeStickerProbe: Sendable {
    private struct Phase { var last: Double?; var gaps: [Double] = []; var cpu: [Double] = []; var gpu: [Double] = [] }
    private let phases = Mutex<[String: Phase]>([:])
    private static let isOn = ProcessInfo.processInfo.arguments.contains("-PlainStickerProbe")

    func note(_ name: String, at time: Double, cpu: Double, _ cb: MTLCommandBuffer) {
        guard Self.isOn else { return }
        phases.withLock {
            var p = $0[name] ?? Phase()
            if let last = p.last, time - last < 0.2 { p.gaps.append(time - last) }
            p.last = time
            p.cpu.append(cpu)
            $0[name] = p
        }
        cb.addCompletedHandler { [weak self] cb in
            let gpu = cb.gpuEndTime - cb.gpuStartTime
            self?.phases.withLock { $0[name]?.gpu.append(gpu) }
        }
    }

    func report(main: Double) {
        guard Self.isOn else { return }
        func line(_ v: [Double]) -> String {
            let s = v.sorted()
            guard !s.isEmpty else { return "-" }
            return String(format: "%.1f/%.1f/%.1f", s[s.count / 2] * 1000, s[s.count * 95 / 100] * 1000, s[s.count - 1] * 1000)
        }
        print(String(format: "[sticker] main thread to draw the words %.2f ms", main * 1000))
        for (name, p) in phases.withLock({ $0 }).sorted(by: { $0.key < $1.key }) {
            print("[sticker] \(name) frames \(p.cpu.count) gap \(line(p.gaps)) cpu \(line(p.cpu)) gpu \(line(p.gpu)) ms (middle/95th/worst)")
        }
    }
}
#endif
#endif
