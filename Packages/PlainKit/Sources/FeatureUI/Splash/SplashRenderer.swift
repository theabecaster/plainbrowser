#if canImport(UIKit)
import Metal
import QuartzCore
import Synchronization
import UIKit
import simd

nonisolated struct SplashError: Error, CustomStringConvertible {
    let description: String
}

/// What the dive needs that doesn't depend on the screen's size: device, compiled pipelines, the
/// splash's pictures as textures and the mesh's index buffer. Built once, off the main thread, as
/// the app launches.
///
/// `@unchecked Sendable`: every property is a `let` set in `init`, and the kit then moves from
/// the build queue to the renderer's builder to the render thread, one owner at a time. The
/// textures and index buffer are only read; the Metal device, queue, pipeline and sampler
/// objects are thread-safe.
nonisolated final class SplashKit: @unchecked Sendable {
    static let sampleCount = 4

    let device: MTLDevice
    let queue: MTLCommandQueue
    let sheet: MTLRenderPipelineState
    let hole: MTLRenderPipelineState
    let sheetDepth: MTLDepthStencilState
    let holeDepth: MTLDepthStencilState
    let smooth: MTLSamplerState
    let exact: MTLSamplerState
    let stretch: MTLSamplerState
    let art: SplashArt
    let mark: MTLTexture
    let field: MTLTexture
    let dawn: MTLTexture
    let indices: MTLBuffer
    let indexCount: Int
    /// The fold: its own shaders and pictures, built only for a splash that folds (not under Reduce Motion).
    let fold: SplashFoldKit?
    /// Library compile, pipeline creation, combined shader compile, and the whole build, in seconds.
    let libraryTime: CFTimeInterval
    let pipelineTime: CFTimeInterval
    let compileTime: CFTimeInterval
    let buildTime: CFTimeInterval
    /// True when every dive pipeline was satisfied directly from the binary archive without recompiling.
    let archiveHit: Bool

    /// `art` is asked for after the shaders are compiled: the pictures are drawn meanwhile.
    /// `fold`: the fold's pictures, likewise; nil when the splash does not fold (Reduce Motion
    /// crossfades with no renderer; the iris-only debug path), which compiles and uploads nothing of the fold's.
    /// `wantsFold` is asked once the dive's part is built: false (the fold's pictures missed the
    /// first frame, so this launch has no fold) skips the fold's part, so the dive never waits for it.
    init(art: () -> SplashArt?, fold foldArt: (() -> SplashFoldArt?)? = nil, wantsFold: () -> Bool = { true },
         cacheDirectory: URL? = nil) throws {
        let start = CACurrentMediaTime()
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw SplashError(description: "no Metal device")
        }
        self.device = device
        self.queue = queue

        let archiveURL = cacheDirectory.map {
            SplashPipelineCache.archiveURL(
                kind: "dive", shaderSource: splashShaderSource, device: device, sampleCount: Self.sampleCount, directory: $0
            )
        }
        let loadedArchive = archiveURL.flatMap { SplashPipelineCache.loadArchive(device: device, url: $0) }
        let libraryStart = CACurrentMediaTime()
        let library = try device.makeLibrary(source: splashShaderSource, options: nil)
        let libraryEnd = CACurrentMediaTime()
        func pipeline(_ vertex: String, _ fragment: String) throws -> (MTLRenderPipelineState, MTLRenderPipelineDescriptor, Bool) {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = library.makeFunction(name: vertex)
            d.fragmentFunction = library.makeFunction(name: fragment)
            d.rasterSampleCount = Self.sampleCount
            d.depthAttachmentPixelFormat = .depth32Float
            let c = d.colorAttachments[0]!
            c.pixelFormat = .bgra8Unorm
            c.isBlendingEnabled = true
            c.sourceRGBBlendFactor = .one
            c.sourceAlphaBlendFactor = .one
            c.destinationRGBBlendFactor = .oneMinusSourceAlpha
            c.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            let (state, hit) = try SplashPipelineCache.makePipeline(device: device, descriptor: d, archive: loadedArchive)
            return (state, d, hit)
        }
        let (sheetPipeline, sheetDesc, sheetHit) = try pipeline("sheet_vertex", "sheet_fragment")
        let (holePipeline, holeDesc, holeHit) = try pipeline("hole_vertex", "hole_fragment")
        let pipelineEnd = CACurrentMediaTime()
        sheet = sheetPipeline
        hole = holePipeline
        let allArchiveHits = sheetHit && holeHit
        archiveHit = allArchiveHits
        if !allArchiveHits, let archiveURL {
            SplashPipelineCache.saveAsync(device: device, descriptors: [sheetDesc, holeDesc], url: archiveURL, kind: "dive")
        }
        libraryTime = libraryEnd - libraryStart
        pipelineTime = pipelineEnd - libraryEnd
        compileTime = pipelineEnd - start

        func depthState(_ compare: MTLCompareFunction, write: Bool) throws -> MTLDepthStencilState {
            let d = MTLDepthStencilDescriptor()
            d.depthCompareFunction = compare
            d.isDepthWriteEnabled = write
            guard let s = device.makeDepthStencilState(descriptor: d) else { throw SplashError(description: "no depth state") }
            return s
        }
        // The rolled rim lies over the sheet it came from: nearer wins.
        sheetDepth = try depthState(.less, write: true)
        // Drawn first, under everything.
        holeDepth = try depthState(.always, write: false)

        func sampler(_ filter: MTLSamplerMinMagFilter, _ address: MTLSamplerAddressMode) throws -> MTLSamplerState {
            let d = MTLSamplerDescriptor()
            d.minFilter = filter
            d.magFilter = filter
            d.mipFilter = .notMipmapped
            d.sAddressMode = address
            d.tAddressMode = address
            guard let s = device.makeSamplerState(descriptor: d) else { throw SplashError(description: "no sampler") }
            return s
        }
        smooth = try sampler(.linear, .clampToZero)
        exact = try sampler(.nearest, .clampToZero)
        stretch = try sampler(.linear, .clampToEdge)

        guard let art = art() else { throw SplashError(description: "no splash pictures") }
        self.art = art
        func texture(_ bitmap: SplashBitmap) throws -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: bitmap.width, height: bitmap.height, mipmapped: false)
            d.usage = .shaderRead
            d.storageMode = .shared
            guard let bytes = bitmap.bytes, let texture = device.makeTexture(descriptor: d) else {
                throw SplashError(description: "no texture")
            }
            texture.replace(region: MTLRegionMake2D(0, 0, bitmap.width, bitmap.height), mipmapLevel: 0, withBytes: bytes,
                            bytesPerRow: bitmap.bytesPerRow)
            return texture
        }
        mark = try texture(art.mark)
        field = try texture(art.field)
        dawn = try texture(art.view)

        let idx = SplashMesh.indices()
        guard let buffer = device.makeBuffer(bytes: idx, length: idx.count * MemoryLayout<UInt16>.stride, options: .storageModeShared) else {
            throw SplashError(description: "no index buffer")
        }
        indices = buffer
        indexCount = idx.count
        // Not a reason to give up the dive: without its fold kit the fold plays in Core Animation.
        fold = wantsFold() ? foldArt.flatMap { draw in try? SplashFoldKit(device: device, queue: queue, art: draw, cacheDirectory: cacheDirectory) } : nil
        buildTime = CACurrentMediaTime() - start
    }

    /// One of the splash's pictures as a texture, read only by the shaders. `mipmapped`: with its
    /// smaller levels made on the GPU (the fold's shadow is blurred by reading them).
    static func texture(_ bitmap: SplashBitmap, device: MTLDevice, queue: MTLCommandQueue, mipmapped: Bool = false) throws -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: bitmap.width, height: bitmap.height, mipmapped: mipmapped)
        d.usage = .shaderRead
        d.storageMode = .shared
        guard let bytes = bitmap.bytes, let texture = device.makeTexture(descriptor: d) else {
            throw SplashError(description: "no texture")
        }
        texture.replace(region: MTLRegionMake2D(0, 0, bitmap.width, bitmap.height), mipmapLevel: 0, withBytes: bytes,
                        bytesPerRow: bitmap.bytesPerRow)
        if mipmapped, let cb = queue.makeCommandBuffer(), let blit = cb.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: texture)
            blit.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
        }
        return texture
    }
}

/// The fold's part of the kit (`splashFoldShaderSource`, Pteron's sticker peel adapted to the P's
/// corner): its pipelines, its four pictures and the corner's mesh. Built with the kit, off the
/// main thread, for a splash that folds.
///
/// `@unchecked Sendable`: every property is a `let` set in `init` and only read after it.
nonisolated final class SplashFoldKit: @unchecked Sendable {
    static var grid: Int { SplashFold.grid }

    let corner: MTLRenderPipelineState
    let shadow: MTLRenderPipelineState
    let quad: MTLRenderPipelineState
    /// The corner over the ring it lies on (equal depth while flat), its shadow just above.
    let cornerDepth: MTLDepthStencilState
    let shadowDepth: MTLDepthStencilState
    /// Linear between mip levels: the shadow blurs by reading smaller ones.
    let blur: MTLSamplerState
    let base: MTLTexture
    let contact: MTLTexture
    let front: MTLTexture
    let back: MTLTexture
    let indices: MTLBuffer
    let indexCount: Int
    let archiveHit: Bool

    init(device: MTLDevice, queue: MTLCommandQueue, art draw: () -> SplashFoldArt?, cacheDirectory: URL? = nil) throws {
        let archiveURL = cacheDirectory.map {
            SplashPipelineCache.archiveURL(
                kind: "fold", shaderSource: splashFoldShaderSource, device: device, sampleCount: SplashKit.sampleCount, directory: $0
            )
        }
        let loadedArchive = archiveURL.flatMap { SplashPipelineCache.loadArchive(device: device, url: $0) }
        let library = try device.makeLibrary(source: splashFoldShaderSource, options: nil)
        func pipeline(_ vertex: String, _ fragment: String) throws -> (MTLRenderPipelineState, MTLRenderPipelineDescriptor, Bool) {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = library.makeFunction(name: vertex)
            d.fragmentFunction = library.makeFunction(name: fragment)
            d.rasterSampleCount = SplashKit.sampleCount
            d.depthAttachmentPixelFormat = .depth32Float
            let c = d.colorAttachments[0]!
            c.pixelFormat = .bgra8Unorm
            c.isBlendingEnabled = true
            c.sourceRGBBlendFactor = .one
            c.sourceAlphaBlendFactor = .one
            c.destinationRGBBlendFactor = .oneMinusSourceAlpha
            c.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            let (state, hit) = try SplashPipelineCache.makePipeline(device: device, descriptor: d, archive: loadedArchive)
            return (state, d, hit)
        }
        let (cornerPipeline, cornerDesc, cornerHit) = try pipeline("corner_vertex", "corner_fragment")
        let (shadowPipeline, shadowDesc, shadowHit) = try pipeline("corner_shadow_vertex", "corner_shadow_fragment")
        let (quadPipeline, quadDesc, quadHit) = try pipeline("quad_vertex", "quad_fragment")
        corner = cornerPipeline
        shadow = shadowPipeline
        quad = quadPipeline
        let allArchiveHits = cornerHit && shadowHit && quadHit
        archiveHit = allArchiveHits
        if !allArchiveHits, let archiveURL {
            SplashPipelineCache.saveAsync(device: device, descriptors: [cornerDesc, shadowDesc, quadDesc], url: archiveURL, kind: "fold")
        }
        func depthState(_ compare: MTLCompareFunction, write: Bool) throws -> MTLDepthStencilState {
            let d = MTLDepthStencilDescriptor()
            d.depthCompareFunction = compare
            d.isDepthWriteEnabled = write
            guard let s = device.makeDepthStencilState(descriptor: d) else { throw SplashError(description: "no depth state") }
            return s
        }
        cornerDepth = try depthState(.lessEqual, write: true)
        shadowDepth = try depthState(.less, write: false)
        let sampler = MTLSamplerDescriptor()
        sampler.minFilter = .linear
        sampler.magFilter = .linear
        sampler.mipFilter = .linear
        sampler.sAddressMode = .clampToZero
        sampler.tAddressMode = .clampToZero
        guard let blur = device.makeSamplerState(descriptor: sampler) else { throw SplashError(description: "no sampler") }
        self.blur = blur
        guard let art = draw() else { throw SplashError(description: "no fold pictures") }
        base = try SplashKit.texture(art.base, device: device, queue: queue)
        contact = try SplashKit.texture(art.shadow, device: device, queue: queue)
        front = try SplashKit.texture(art.front, device: device, queue: queue, mipmapped: true)
        back = try SplashKit.texture(art.back, device: device, queue: queue)
        let n = Self.grid
        var idx: [UInt16] = []
        idx.reserveCapacity((n - 1) * (n - 1) * 6)
        for row in 0..<(n - 1) {
            for col in 0..<(n - 1) {
                let i = UInt16(row * n + col), right = i + 1, down = i + UInt16(n)
                // Clockwise on screen while flat, so the paper side is the front face.
                idx += [i, right, down, right, down + 1, down]
            }
        }
        guard let buffer = device.makeBuffer(bytes: idx, length: idx.count * MemoryLayout<UInt16>.stride, options: .storageModeShared) else {
            throw SplashError(description: "no index buffer")
        }
        indices = buffer
        indexCount = idx.count
    }
}

/// Frame timing for the launch log, per drawn frame: the display link's target presentation time
/// (gaps show skipped refreshes), CPU encode time, GPU time, and whether the GPU finished after
/// the frame was due on screen.
nonisolated struct SplashStats: Sendable {
    var targets: [CFTimeInterval] = []
    /// How long before its target each frame's callback ran: what the frame had left.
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

/// Draws the dive into a `CAMetalLayer` from its own thread, clocked by a `CAMetalDisplayLink`,
/// so main-thread work while the app starts underneath can't stall it. `make` draws the still
/// first frame off the main thread; the main thread presents it in the transaction that hides
/// the Core Animation splash (`presentFirstFrame`), so the swap is atomic; `start()` then hands
/// over to the render thread.
///
/// `@unchecked Sendable`: one thread at a time owns the Metal state: the builder in `make`, the
/// main thread until `start()`, the render thread after it. `cancelled` is atomic and `stats`
/// sits behind a mutex.
nonisolated final class SplashRenderer: NSObject, CAMetalDisplayLinkDelegate, @unchecked Sendable {
    let layer = CAMetalLayer()
    private var kit: SplashKit?
    private let timeline: SplashTimeline
    private let mesh: MTLBuffer
    /// The dive's start on `CACurrentMediaTime()`'s clock, the base of the Core Animation `beginTime`s.
    private let t0: CFTimeInterval
    /// Debug slow motion: 1 is normal speed.
    private let slow: Double
    /// The corner folds first (`SplashFold`), ending `SplashFold.settle` before the dive's start.
    /// Nil when this renderer draws the dive alone.
    private let fold: SplashFoldKit?
    /// Whether it draws the fold before the dive.
    var folds: Bool { fold != nil }
    /// The landed fold's still frame is drawn: nothing more until the dive.
    private var landed = false
    private let onLanded: (@Sendable () -> Void)?
    private var msaa: MTLTexture?
    private var depth: MTLTexture?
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
    /// The render thread's run loop while it runs, so `cancel` can wake it.
    private let loop = Mutex<CFRunLoop?>(nil)
    private let stats = Mutex(SplashStats())
    private let onFinish: @Sendable (SplashStats) -> Void

    private init(kit: SplashKit, timeline: SplashTimeline, mesh: MTLBuffer, t0: CFTimeInterval, slow: Double,
                 fold: SplashFoldKit?, onLanded: (@Sendable () -> Void)?, onFinish: @escaping @Sendable (SplashStats) -> Void) {
        self.kit = kit
        self.fold = fold
        self.onLanded = onLanded
        self.timeline = timeline
        self.mesh = mesh
        self.t0 = t0
        self.slow = slow
        self.onFinish = onFinish
        super.init()
        let layout = timeline.layout
        layer.device = kit.device
        layer.pixelFormat = .bgra8Unorm          // blend in gamma space, as Core Animation does
        layer.colorspace = SplashColor.space
        layer.isOpaque = false
        layer.framebufferOnly = true
        layer.contentsScale = layout.scale
        layer.frame = CGRect(origin: .zero, size: layout.size)
        layer.drawableSize = CGSize(width: (layout.size.width * layout.scale).rounded(), height: (layout.size.height * layout.scale).rounded())
        layer.maximumDrawableCount = 3
        encodeTimes.reserveCapacity(160)
        targets.reserveCapacity(160)
        leads.reserveCapacity(160)
    }

    /// Builds a renderer whose still first frame is drawn and scheduled, ready to swap in. Off
    /// the main thread: the first GPU submission waits several milliseconds.
    ///
    /// `wanted` says whether the splash still wants a renderer (it has not ended, and has not
    /// chosen Core Animation): it is read before anything is made, and the frame goes to the GPU
    /// under it, so nothing is drawn for a splash that is gone or an app in the background.
    /// `folds`: a renderer whose first frame is the corner lying flat and which draws
    /// the fold before the dive (`onLanded` once it has landed, from the render thread).
    static func make(kit: SplashKit, layout: SplashLayout, t0: CFTimeInterval, slow: Double, wanted: SplashFlag,
                     folds: Bool = false, onLanded: (@Sendable () -> Void)? = nil,
                     onFinish: @escaping @Sendable (SplashStats) -> Void) throws -> SplashRenderer {
        guard wanted.isSet else { throw SplashError(description: "not wanted any more") }
        guard !folds || kit.fold != nil else { throw SplashError(description: "no fold kit") }
        // The pictures must be at the screen's scale, or the swap would show.
        guard abs(kit.art.scale - layout.scale) < 0.01 else { throw SplashError(description: "pictures are not at the screen's scale") }
        let vertices = SplashMesh.vertices(window: Float(layout.holeRadius), far: Float(hypot(layout.size.width, layout.size.height)))
        guard let mesh = kit.device.makeBuffer(bytes: vertices, length: vertices.count * MemoryLayout<SIMD4<Float>>.stride,
                                               options: .storageModeShared) else {
            throw SplashError(description: "no mesh")
        }
        // A thread without a run loop never commits an implicit transaction: commit the layer's setup.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let r = SplashRenderer(kit: kit, timeline: SplashTimeline(layout: layout, theme: kit.art.theme), mesh: mesh, t0: t0,
                               slow: slow, fold: folds ? kit.fold : nil, onLanded: onLanded, onFinish: onFinish)
        r.layer.presentsWithTransaction = true
        CATransaction.commit()
        let begin = CACurrentMediaTime()
        guard let drawable = r.layer.nextDrawable(), let cb = r.encode(t: -1, into: drawable.texture) else {
            throw SplashError(description: "no first frame")
        }
        // Committed only while still wanted, and the splash's end waits for this to finish.
        guard wanted.whileSet({ cb.commit() }) else { throw SplashError(description: "not wanted any more") }
        cb.waitUntilScheduled()
        r.firstDrawable = drawable
        let spent = CACurrentMediaTime() - begin
        r.stats.withLock { $0.firstFrame = spent }
        return r
    }

    /// Shows the first frame with the caller's `CATransaction`. Main thread, before `start()`.
    func presentFirstFrame() {
        firstDrawable?.present()
        firstDrawable = nil
    }

    /// Main-thread time of the swap, for the launch log.
    func noteSwap(_ seconds: CFTimeInterval) {
        stats.withLock { $0.swap = seconds }
    }

    /// Hands the renderer to its own thread, which draws every later frame and then frees everything.
    /// Call after committing the transaction that presented the first frame.
    func start() {
        layer.presentsWithTransaction = false
        let thread = Thread { [self] in self.renderLoop() }
        thread.name = "PlainSplash"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// Stops early (the splash went away, or the app left the foreground). Any thread. Nothing
    /// more is drawn: the render thread is woken to stop, whether or not the display link ever
    /// calls again. A renderer that never started is simply freed.
    func cancel() {
        cancelled.store(true, ordering: .relaxed)
        stopped.withLock { $0 = true }
        loop.withLock { loop in
            guard let loop else { return }
            CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { [self] in self.finish() }
            CFRunLoopWakeUp(loop)
        }
    }

    private func renderLoop() {
        let link = CAMetalDisplayLink(metalLayer: layer)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        link.delegate = self
        link.add(to: .current, forMode: .default)
        self.link = link
        loop.withLock { $0 = CFRunLoopGetCurrent() }
        // Cancelled before the thread got here: nothing woke it.
        if cancelled.load(ordering: .relaxed) { running = false }
        while running {
            _ = RunLoop.current.run(mode: .default, before: .distantFuture)
        }
        loop.withLock { $0 = nil }
        link.invalidate()
        self.link = nil
        msaa = nil
        depth = nil
        kit = nil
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
        // Cancelled: stop without drawing.
        guard running, !cancelled.load(ordering: .relaxed) else { return finish() }
        let t = (update.targetPresentationTimestamp - t0) / slow
        let done = t >= SplashTimeline.duration
        // Until the dive starts, the first frame (presented on the main thread) is still right;
        // with a fold, the fold is drawn first, then its landed frame once.
        if t < 0 && !done {
            guard fold != nil, !landed, t + SplashFold.added >= 0 else { return }
        }
        let begin = CACurrentMediaTime()
        leads.append(update.targetPresentationTimestamp - begin)
        // The last frame is empty: the opening has cleared the screen by then.
        guard let cb = encode(t: done ? .infinity : t, into: update.drawable.texture) else { return finish() }
        if fold != nil, !landed, t < 0, t + SplashFold.added >= SplashFold.duration {
            landed = true
            onLanded?()
        }
        let due = update.targetPresentationTimestamp
        cb.addCompletedHandler { [self] cb in
            let gpu = cb.gpuEndTime - cb.gpuStartTime
            let late = cb.gpuEndTime > due
            self.stats.withLock {
                $0.gpu.append(gpu)
                if late { $0.late += 1 }
            }
        }
        // Handed to the GPU unless `cancel` got in first; `cancel` waits for a hand-over under way.
        let committed = stopped.withLock { stopped -> Bool in
            guard !stopped else { return false }
            cb.present(update.drawable)
            cb.commit()
            return true
        }
        guard committed else { return finish() }
        encodeTimes.append(CACurrentMediaTime() - begin)
        targets.append(due)
        if done { finish() }
    }

    private func finish() {
        running = false
        CFRunLoopStop(CFRunLoopGetCurrent())
    }

    /// One frame: what is in the opening, then the sheet. `t = .infinity` draws nothing (a clear
    /// frame); `t < 0` the still splash.
    private func encode(t: Double, into target: MTLTexture) -> MTLCommandBuffer? {
        guard let kit, let cb = kit.queue.makeCommandBuffer() else { return nil }
        if msaa?.width != target.width || msaa?.height != target.height {
            msaa = makeTarget(kit, .bgra8Unorm, target)
            depth = makeTarget(kit, .depth32Float, target)
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = msaa
        pass.colorAttachments[0].resolveTexture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.colorAttachments[0].storeAction = .multisampleResolve
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.clearDepth = 1
        pass.depthAttachment.storeAction = .dontCare
        guard let enc = cb.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        // The fold, until it has landed: the ring without its fold, then the corner over it.
        if let fold, t < 0, t + SplashFold.added < SplashFold.duration {
            encodeFold(fold, kit: kit, at: max(t + SplashFold.added, 0), into: enc)
            enc.endEncoding()
            return cb
        }
        if t.isFinite {
            var u = timeline.uniforms(at: t)
            let size = MemoryLayout<SplashUniforms>.stride
            enc.setCullMode(.none)
            enc.setFrontFacing(.clockwise)
            enc.setVertexBytes(&u, length: size, index: 0)
            enc.setFragmentBytes(&u, length: size, index: 0)
            enc.setFragmentSamplerState(kit.smooth, index: 0)
            enc.setFragmentSamplerState(kit.exact, index: 1)
            enc.setFragmentSamplerState(kit.stretch, index: 2)

            enc.setRenderPipelineState(kit.hole)
            enc.setDepthStencilState(kit.holeDepth)
            enc.setFragmentTexture(kit.dawn, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)

            enc.setRenderPipelineState(kit.sheet)
            enc.setDepthStencilState(kit.sheetDepth)
            enc.setVertexBuffer(mesh, offset: 0, index: 1)
            enc.setFragmentTexture(kit.mark, index: 0)
            enc.setFragmentTexture(kit.field, index: 1)
            enc.drawIndexedPrimitives(type: .triangle, indexCount: kit.indexCount, indexType: .uint16,
                                      indexBuffer: kit.indices, indexBufferOffset: 0)
        }
        enc.endEncoding()
        return cb
    }

    /// One frame of the fold, `f` seconds into the turn: the dawn and the field as on the still
    /// frame, the ring without its fold, the fold's baked contact shadow coming in as it lands,
    /// then the corner (two-sided) and its shadow.
    private func encodeFold(_ fold: SplashFoldKit, kit: SplashKit, at f: Double, into enc: MTLRenderCommandEncoder) {
        var u = timeline.uniforms(at: -1)
        let size = MemoryLayout<SplashUniforms>.stride
        enc.setCullMode(.none)
        enc.setFrontFacing(.clockwise)
        enc.setVertexBytes(&u, length: size, index: 0)
        enc.setFragmentBytes(&u, length: size, index: 0)
        enc.setFragmentSamplerState(kit.smooth, index: 0)
        enc.setFragmentSamplerState(kit.exact, index: 1)
        enc.setFragmentSamplerState(kit.stretch, index: 2)

        enc.setRenderPipelineState(kit.hole)
        enc.setDepthStencilState(kit.holeDepth)
        enc.setFragmentTexture(kit.dawn, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)

        enc.setRenderPipelineState(kit.sheet)
        enc.setDepthStencilState(kit.sheetDepth)
        enc.setVertexBuffer(mesh, offset: 0, index: 1)
        enc.setFragmentTexture(fold.base, index: 0)
        enc.setFragmentTexture(kit.field, index: 1)
        enc.drawIndexedPrimitives(type: .triangle, indexCount: kit.indexCount, indexType: .uint16,
                                  indexBuffer: kit.indices, indexBufferOffset: 0)

        var v = SplashFold.uniforms(at: f, layout: timeline.layout)
        let foldSize = MemoryLayout<SplashFoldUniforms>.stride
        enc.setVertexBytes(&v, length: foldSize, index: 0)
        enc.setFragmentBytes(&v, length: foldSize, index: 0)
        if v.shade.z > 0.002 {
            enc.setRenderPipelineState(fold.quad)
            enc.setDepthStencilState(kit.holeDepth)
            enc.setFragmentTexture(fold.contact, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        enc.setRenderPipelineState(fold.corner)
        enc.setDepthStencilState(fold.cornerDepth)
        enc.setFragmentTexture(fold.front, index: 0)
        enc.setFragmentTexture(fold.back, index: 1)
        enc.drawIndexedPrimitives(type: .triangle, indexCount: fold.indexCount, indexType: .uint16,
                                  indexBuffer: fold.indices, indexBufferOffset: 0)
        enc.setRenderPipelineState(fold.shadow)
        enc.setDepthStencilState(fold.shadowDepth)
        enc.setFragmentSamplerState(fold.blur, index: 0)
        enc.setFragmentTexture(fold.front, index: 0)
        enc.drawIndexedPrimitives(type: .triangle, indexCount: fold.indexCount, indexType: .uint16,
                                  indexBuffer: fold.indices, indexBufferOffset: 0)
    }

    /// Multisampled color and depth, never stored: tile memory only on Apple GPUs.
    private func makeTarget(_ kit: SplashKit, _ format: MTLPixelFormat, _ like: MTLTexture) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: like.width, height: like.height, mipmapped: false)
        d.textureType = .type2DMultisample
        d.sampleCount = SplashKit.sampleCount
        d.usage = .renderTarget
        #if targetEnvironment(simulator)
        d.storageMode = .private
        #else
        d.storageMode = .memoryless
        #endif
        return kit.device.makeTexture(descriptor: d)
    }
}

/// Disk-cached `MTLBinaryArchive` for the splash's render pipelines, keyed by shader source hash,
/// GPU device name, OS version, sample count and pixel formats. All file I/O and serialization
/// run off the main thread and fail gracefully back to source compilation.
nonisolated enum SplashPipelineCache {
    static let archiveVersion: UInt32 = 1

    /// Attempts a strict archive lookup using `.failOnBinaryArchiveMiss` so incomplete or
    /// mismatched archives are detected and rebuilt instead of silently compiling every launch.
    static func makePipeline(
        device: MTLDevice,
        descriptor: MTLRenderPipelineDescriptor,
        archive: (any MTLBinaryArchive)?
    ) throws -> (state: MTLRenderPipelineState, archiveHit: Bool) {
        if let archive {
            descriptor.binaryArchives = [archive]
            if let state = try? device.makeRenderPipelineState(
                descriptor: descriptor, options: .failOnBinaryArchiveMiss, reflection: nil
            ) {
                return (state, true)
            }
            descriptor.binaryArchives = nil
        }
        return (try device.makeRenderPipelineState(descriptor: descriptor), false)
    }

    static func archiveURL(kind: String, shaderSource: String, device: MTLDevice, sampleCount: Int, directory: URL) -> URL {
        var hash = SplashDiskCache.FNV64()
        hash.mix(archiveVersion)
        hash.mix(kind)
        hash.mix(shaderSource)
        hash.mix(device.name)
        hash.mix(ProcessInfo.processInfo.operatingSystemVersionString)
        hash.mix(UInt32(sampleCount))
        hash.mix(UInt64(MTLPixelFormat.bgra8Unorm.rawValue))
        hash.mix(UInt64(MTLPixelFormat.depth32Float.rawValue))
        return directory.appending(path: "splash-\(kind)-v\(archiveVersion)-\(hash.hex).metallib")
    }

    static func loadArchive(device: MTLDevice, url: URL) -> (any MTLBinaryArchive)? {
        #if targetEnvironment(simulator)
        return nil
        #else
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let desc = MTLBinaryArchiveDescriptor()
        desc.url = url
        do {
            return try device.makeBinaryArchive(descriptor: desc)
        } catch {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        #endif
    }

    private nonisolated struct PendingSave: @unchecked Sendable {
        let device: MTLDevice
        let descriptors: [MTLRenderPipelineDescriptor]
        let url: URL
        let kind: String

        func write() {
            let dir = url.deletingLastPathComponent()
            let fm = FileManager.default
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let desc = MTLBinaryArchiveDescriptor()
            desc.url = nil
            guard let archive = try? device.makeBinaryArchive(descriptor: desc) else { return }
            for descriptor in descriptors {
                descriptor.binaryArchives = nil
                do {
                    try archive.addRenderPipelineFunctions(descriptor: descriptor)
                } catch {
                    return
                }
            }
            let tmp = dir.appending(path: ".\(url.lastPathComponent).\(UUID().uuidString).tmp")
            do {
                try archive.serialize(to: tmp)
                if fm.fileExists(atPath: url.path) {
                    _ = try fm.replaceItemAt(url, withItemAt: tmp)
                } else {
                    try fm.moveItem(at: tmp, to: url)
                }
            } catch {
                try? fm.removeItem(at: tmp)
                return
            }
            // Remove older archives for this kind (e.g. after an OS update or shader change).
            let prefix = "splash-\(kind)-"
            let keep = url.lastPathComponent
            if let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                for file in files where file.lastPathComponent.hasPrefix(prefix) && file.lastPathComponent != keep {
                    try? fm.removeItem(at: file)
                }
            }
        }
    }

    static func saveAsync(device: MTLDevice, descriptors: [MTLRenderPipelineDescriptor], url: URL, kind: String) {
        #if targetEnvironment(simulator)
        // iOS Simulator's virtual Metal driver aborts inside MTLLoader sliceIDForDevice: when
        // serializing an MTLBinaryArchive. Real iOS devices cache the compiled pipelines normally.
        return
        #else
        let pending = PendingSave(device: device, descriptors: descriptors, url: url, kind: kind)
        DispatchQueue.global(qos: .utility).async { pending.write() }
        #endif
    }
}
#endif
