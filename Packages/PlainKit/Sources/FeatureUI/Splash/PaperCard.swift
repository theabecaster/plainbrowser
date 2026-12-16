#if canImport(UIKit)
import Metal
import QuartzCore
import Synchronization
import UIKit
import simd

/// What the Passport card's renderer needs that no card changes: pipelines, samplers and the
/// meshes' index buffers. Built once, off the main thread, the first time a Passport opens, with the
/// splash's parts (`PaperMetal`, `SplashPipelineCache` kind "card").
///
/// `@unchecked Sendable`: every property is a `let` set in `init` and only read after it; Metal's
/// device, queue, pipeline and sampler objects are thread-safe.
nonisolated final class PaperCardKit: @unchecked Sendable {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let face: MTLRenderPipelineState
    let edge: MTLRenderPipelineState
    let shadow: MTLRenderPipelineState
    let faceDepth: MTLDepthStencilState
    let shadowDepth: MTLDepthStencilState
    let smooth: MTLSamplerState
    let blur: MTLSamplerState
    let faceIndices: MTLBuffer
    let faceIndexCount: Int
    let shadowIndices: MTLBuffer
    let shadowIndexCount: Int
    /// Bound where the back has no code yet: one clear texel.
    let noCode: MTLTexture
    let buildTime: CFTimeInterval

    init(cacheDirectory: URL?) throws {
        let start = CACurrentMediaTime()
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw SplashError(description: "no Metal device")
        }
        self.device = device
        self.queue = queue
        let archiveURL = cacheDirectory.map {
            SplashPipelineCache.archiveURL(kind: "card", shaderSource: paperCardShaderSource, device: device,
                                           sampleCount: SplashKit.sampleCount, directory: $0)
        }
        let archive = archiveURL.flatMap { SplashPipelineCache.loadArchive(device: device, url: $0) }
        let library = try device.makeLibrary(source: paperCardShaderSource, options: nil)
        let (face, faceDesc, faceHit) = try PaperMetal.pipeline(device: device, library: library, vertex: "face_vertex", fragment: "face_fragment", archive: archive)
        let (edge, edgeDesc, edgeHit) = try PaperMetal.pipeline(device: device, library: library, vertex: "edge_vertex", fragment: "edge_fragment", archive: archive)
        let (shadow, shadowDesc, shadowHit) = try PaperMetal.pipeline(device: device, library: library, vertex: "shadow_vertex", fragment: "shadow_fragment", archive: archive)
        self.face = face
        self.edge = edge
        self.shadow = shadow
        if !(faceHit && edgeHit && shadowHit), let archiveURL {
            SplashPipelineCache.saveAsync(device: device, descriptors: [faceDesc, edgeDesc, shadowDesc], url: archiveURL, kind: "card")
        }
        // The face up is nearer than the one under it and the edge between: nearer wins.
        faceDepth = try PaperMetal.depthState(device: device, .less, write: true)
        // The shadow lies on the page, under everything.
        shadowDepth = try PaperMetal.depthState(device: device, .always, write: false)
        smooth = try PaperMetal.sampler(device: device, .linear, .clampToEdge)
        blur = try PaperMetal.sampler(device: device, .linear, .clampToZero, mip: .linear)
        func buffer(_ idx: [UInt16]) throws -> MTLBuffer {
            guard let b = device.makeBuffer(bytes: idx, length: idx.count * MemoryLayout<UInt16>.stride, options: .storageModeShared) else {
                throw SplashError(description: "no index buffer")
            }
            return b
        }
        let faces = PaperMetal.gridIndices(columns: PaperCardMesh.faceColumns, rows: PaperCardMesh.faceRows)
        let shadows = PaperMetal.gridIndices(columns: PaperCardMesh.shadowColumns, rows: PaperCardMesh.shadowRows)
        var clear: UInt32 = 0
        noCode = try PaperMetal.texture(bytes: &clear, width: 1, height: 1, bytesPerRow: 4, device: device, queue: queue)
        faceIndices = try buffer(faces)
        faceIndexCount = faces.count
        shadowIndices = try buffer(shadows)
        shadowIndexCount = shadows.count
        buildTime = CACurrentMediaTime() - start
        warmUp()
    }

    /// One tiny frame with every pipeline, drawn here, off the main thread: Metal finishes a
    /// pipeline's compile on its first use, and that first use must not be the first frame of a
    /// turn, drawn on the main thread (it held the Duo's first turn of a launch for a second).
    private func warmUp() {
        func target(_ format: MTLPixelFormat, samples: Int) -> MTLTexture? {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: 16, height: 16, mipmapped: false)
            d.textureType = samples > 1 ? .type2DMultisample : .type2D
            d.sampleCount = samples
            d.usage = .renderTarget
            d.storageMode = .private
            return device.makeTexture(descriptor: d)
        }
        guard let color = target(.bgra8Unorm, samples: SplashKit.sampleCount), let resolve = target(.bgra8Unorm, samples: 1),
              let depth = target(.depth32Float, samples: SplashKit.sampleCount),
              let outline = device.makeBuffer(length: 64 * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared),
              let cb = queue.makeCommandBuffer() else { return }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].resolveTexture = resolve
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .multisampleResolve
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        guard let enc = cb.makeRenderCommandEncoder(descriptor: pass) else { return }
        var u = PaperCardUniforms(view: SIMD4(16, 16, 100, 0.5), card: SIMD4(8, 5, 0.1, 0), turn: SIMD4(1, 0, 0, 0),
                                  sheen0: .zero, sheen1: .zero, glint: .zero, ground: .zero, edge: .zero,
                                  shadowFront: .zero, shadowBack: .zero, shadow: SIMD4(1, 1, 1, 0), codeRect: .zero, code: .zero)
        let stride = MemoryLayout<PaperCardUniforms>.stride
        enc.setVertexBytes(&u, length: stride, index: 0)
        enc.setFragmentBytes(&u, length: stride, index: 0)
        enc.setFragmentSamplerState(smooth, index: 0)
        enc.setFragmentSamplerState(blur, index: 1)
        for i in 0...5 { enc.setFragmentTexture(noCode, index: i) }
        enc.setRenderPipelineState(shadow)
        enc.setDepthStencilState(shadowDepth)
        enc.drawIndexedPrimitives(type: .triangle, indexCount: shadowIndexCount, indexType: .uint16, indexBuffer: shadowIndices, indexBufferOffset: 0)
        enc.setDepthStencilState(faceDepth)
        enc.setRenderPipelineState(edge)
        enc.setVertexBuffer(outline, offset: 0, index: 1)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 8)
        enc.setRenderPipelineState(face)
        enc.drawIndexedPrimitives(type: .triangle, indexCount: faceIndexCount, indexType: .uint16, indexBuffer: faceIndices,
                                  indexBufferOffset: 0, instanceCount: 2)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
    }

    private static let shared = Mutex<PaperCardKit?>(nil)
    private static let lastErrorBox = Mutex<String?>(nil)
    /// Why the kit could not be built, for the probe.
    static var lastError: String? { lastErrorBox.withLock { $0 } }

    /// The kit, built once per process on a utility queue; nil where there is no Metal.
    static func load() async -> PaperCardKit? {
        if let kit = shared.withLock({ $0 }) { return kit }
        return await withCheckedContinuation { done in
            DispatchQueue.global(qos: .utility).async {
                let kit = shared.withLock { kit -> PaperCardKit? in
                    if let kit { return kit }
                    do {
                        kit = try PaperCardKit(cacheDirectory: SplashDiskCache.directory())
                    } catch {
                        lastErrorBox.withLock { $0 = String(describing: error).prefix(160).description }
                    }
                    return kit
                }
                done.resume(returning: kit)
            }
        }
    }
}

/// A picture's pixels, ready to upload: BGRA premultiplied (`bgra8Unorm`, sRGB) or one byte of
/// coverage (`r8Unorm`).
nonisolated struct PaperBitmap: Sendable {
    var bytes: Data
    var width: Int
    var height: Int
    var bytesPerRow: Int
    var format: MTLPixelFormat

    var byteCount: Int { bytes.count }
}

/// The card's pictures and what the shader needs to lay them out (`PassportCardPictures` makes
/// them). Everything in points except the bitmaps.
nonisolated struct PaperCardPictures: Sendable {
    var key: Int
    var width: CGFloat
    var height: CGFloat
    var scale: CGFloat
    var radius: CGFloat
    var shadowMargin: CGFloat
    var front: PaperBitmap
    var ink: PaperBitmap
    /// The light's hue band and its white glint, one row each (`PassportCardLight`).
    var sheen: PaperBitmap
    var glint: PaperBitmap
    var back: PaperBitmap
    var shadowFront: PaperBitmap
    var shadowBack: PaperBitmap
    var ground: SIMD3<Float>
    var edge: SIMD3<Float>
    var shadowFrontColor: SIMD3<Float>
    var shadowBackColor: SIMD3<Float>
    /// 0: the sheen multiplies the paper (light), 1: it lightens it (dark).
    var sheenMode: Float
    var showsSheen: Bool

    var byteCount: Int {
        [front, ink, sheen, glint, back, shadowFront, shadowBack].reduce(0) { $0 + $1.byteCount }
    }
}

/// The pictures as textures, made off the main thread from `PaperCardPictures`.
///
/// `@unchecked Sendable`: `let`s set in `init`, read only after.
nonisolated final class PaperCardArt: @unchecked Sendable {
    let pictures: PaperCardPictures
    let front: MTLTexture
    let ink: MTLTexture
    let sheen: MTLTexture
    let glint: MTLTexture
    let back: MTLTexture
    let shadowFront: MTLTexture
    let shadowBack: MTLTexture
    let outline: MTLBuffer
    let outlineCount: Int
    /// The textures' memory, mip levels included (bytes).
    let byteCount: Int

    var key: Int { pictures.key }

    /// A one-byte picture with its smaller levels made here, each the mean of four (no GPU work: a
    /// picture may be uploaded as the app leaves the foreground).
    static func mipmapped(_ b: PaperBitmap, kit: PaperCardKit) throws -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: b.width, height: b.height, mipmapped: true)
        d.usage = .shaderRead
        d.storageMode = .shared
        guard let texture = kit.device.makeTexture(descriptor: d) else { throw SplashError(description: "no texture") }
        var level = [UInt8](b.bytes)
        var w = b.width, h = b.height
        for mip in 0..<texture.mipmapLevelCount {
            level.withUnsafeBytes { raw in
                texture.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: mip, withBytes: raw.baseAddress!, bytesPerRow: w)
            }
            guard w > 1 || h > 1 else { break }
            let nw = max(1, w / 2), nh = max(1, h / 2)
            var next = [UInt8](repeating: 0, count: nw * nh)
            for y in 0..<nh {
                for x in 0..<nw {
                    let x0 = min(2 * x, w - 1), x1 = min(2 * x + 1, w - 1), y0 = min(2 * y, h - 1), y1 = min(2 * y + 1, h - 1)
                    let sum = Int(level[y0 * w + x0]) + Int(level[y0 * w + x1]) + Int(level[y1 * w + x0]) + Int(level[y1 * w + x1])
                    next[y * nw + x] = UInt8((sum + 2) / 4)
                }
            }
            level = next
            w = nw
            h = nh
        }
        return texture
    }

    init(_ p: PaperCardPictures, kit: PaperCardKit) throws {
        pictures = p
        func texture(_ b: PaperBitmap, mipmapped: Bool = false) throws -> MTLTexture {
            try b.bytes.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { throw SplashError(description: "no picture") }
                return try PaperMetal.texture(bytes: base, width: b.width, height: b.height, bytesPerRow: b.bytesPerRow,
                                              format: b.format, device: kit.device, queue: kit.queue, mipmapped: mipmapped)
            }
        }
        front = try texture(p.front)
        ink = try texture(p.ink)
        sheen = try texture(p.sheen)
        glint = try texture(p.glint)
        back = try texture(p.back)
        shadowFront = try Self.mipmapped(p.shadowFront, kit: kit)
        shadowBack = try Self.mipmapped(p.shadowBack, kit: kit)
        let points = PaperCardMesh.outline(width: Float(p.width), height: Float(p.height), radius: Float(p.radius))
        guard let buffer = kit.device.makeBuffer(bytes: points, length: points.count * MemoryLayout<SIMD4<Float>>.stride,
                                                 options: .storageModeShared) else {
            throw SplashError(description: "no outline")
        }
        outline = buffer
        outlineCount = points.count
        byteCount = p.front.byteCount + p.ink.byteCount + p.sheen.byteCount + p.glint.byteCount + p.back.byteCount
            + (p.shadowFront.byteCount + p.shadowBack.byteCount) * 4 / 3
    }
}

/// What the renderer draws, set from the main thread and from the motion queue, read by the render
/// thread under one lock.
nonisolated struct PaperCardState: Sendable {
    enum Drive: Sendable, Equatable {
        /// Still at this angle.
        case rest(Double)
        /// Under the finger.
        case drag(Double)
        case spring(PaperCardSpring)
    }

    var drive: Drive = .rest(0)
    /// The phone's tilt: the two latest samples (time, value), interpolated between at draw time.
    var tilt: (previous: (Double, SIMD2<Float>), latest: (Double, SIMD2<Float>)) = ((0, .zero), (0, .zero))
    var quiet = false
    /// When `quiet` last changed: the grey comes and goes over the live card's crossfade.
    var quietSince: Double = 0
    /// The angle on screen and how fast it moves (degrees, degrees a second), for a drag that catches
    /// a turn in the middle.
    var shown: (angle: Double, velocity: Double) = (0, 0)
    /// Something changed that the last frame does not show.
    var dirty = true
    /// A code is on its way for the back (it is issued as the back comes up): until this time the
    /// turn waits just short of edge-on rather than show a back without it.
    var codeAwaited: Double?
    /// A turn's spring not drawn yet: its first frame starts it where a frame after the touch
    /// would be, however late the renderer is (nothing jumps ahead).
    var springUndrawn = false
    /// The tilt the link was last woken for.
    var wokenTilt: SIMD2<Float> = .zero
    /// The last frame's time, to hold a spring while the code is awaited.
    var lastTime: Double?
}

/// Draws the Passport card into a `CAMetalLayer` from its own thread, clocked by a
/// `CAMetalDisplayLink` that runs only while something moves (the splash's method, its parts:
/// `PaperMetal`). The main thread sets what to draw (`update`) and presents the first frame with its
/// transaction when the card goes from the live view to this one (`presentFirstFrame`); every
/// other frame is the render thread's.
///
/// Ownership, in one place: this renderer owns its `CAMetalLayer`, the layer's drawables, the
/// multisampled targets and the `CAMetalDisplayLink`. The link and every drawable after the first
/// frame belong to the render thread; the main thread takes a drawable only in
/// `presentFirstFrame`, with the link removed first (a layer a link drives gives no other
/// drawable). What stops them: `setLinked(false)` (the layer hidden, a first frame coming),
/// `suspend()` (the app leaving the foreground: no GPU work in the background), `stop()` (the
/// Passport closing: the thread ends, the link is invalidated, the targets freed). A frame is
/// worked out, encoded and committed under `drawing`, so none is in flight once these return.
///
/// `@unchecked Sendable`: the Metal targets and the link belong to the render thread once it runs;
/// `state` sits behind a mutex; `art` is swapped under it.
nonisolated final class PaperCardRenderer: NSObject, CAMetalDisplayLinkDelegate, @unchecked Sendable {
    let layer = CAMetalLayer()
    let kit: PaperCardKit
    private let state = Mutex(PaperCardState())
    private let artBox = Mutex<PaperCardArt?>(nil)
    /// The code on the back: its picture (whole pixels to a module), where it lies on the back
    /// (points), and when it began to fade in (nil: shown whole). Apart from the pictures, so a new
    /// code never waits for them and an old one is never shown: it is cleared the moment the code
    /// changes (`setCode(nil)`).
    private struct Code: @unchecked Sendable {
        var texture: MTLTexture?
        var rect: CGRect = .zero
        var fadeFrom: Double?
        /// Counts the changes: a frame encoded with an older one is encoded again.
        var generation = 0
    }
    private let code = Mutex(Code())
    /// The code fades in as the live back's image does.
    static let codeFade = 0.2
    /// The quiet state's grey comes in and goes over this (the live card's crossfade).
    static let quietFade = 0.2
    private let loop = Mutex<CFRunLoop?>(nil)
    private let wanted = Atomic(true)
    /// The app is not in the foreground: nothing is drawn or committed. A renderer made while the
    /// app is not active starts suspended.
    private let suspended = Atomic(false)
    /// The link the main thread asked for, and whether one drives the layer now.
    private let linkWanted = Atomic(false)
    private let linkActive = Atomic(false)
    /// The last command buffer handed to the GPU, so suspension can wait until it is scheduled.
    private var lastCommit: MTLCommandBuffer?
    private var link: CAMetalDisplayLink?
    private var msaa: MTLTexture?
    private var depth: MTLTexture?
    /// The last frame's sheen position (pixels) and angle, so a still phone draws nothing.
    private var lastDrawn: (angle: Double, sheen: SIMD2<Float>, quiet: Bool, time: Double)?
    /// Where the sheen last moved from, and when: within `settleTime` of it the sheen is moving and
    /// follows every quarter pixel; after it, it must move `stillPixels` from there to start again.
    private var anchor: (sheen: SIMD2<Float>, time: Double)?
    private var idleSince: CFTimeInterval?
    /// Held while a frame is worked out, encoded and committed: the render thread's frames and the
    /// main thread's first frame never overlap (they share the targets and `lastDrawn`).
    private let drawing = NSLock()
    /// Debug frame strips run the turn slower (`SpringDriver.debugTimeScale`).
    var timeScale: Double = 1
    /// The turn landed at this angle (main thread).
    var onLanded: (@MainActor (Double) -> Void)?
    /// A turn's first frame was drawn: its target time (main thread), for the probe.
    var onFirstFrame: (@MainActor (CFTimeInterval) -> Void)?
    private let firstFramePending = Atomic(false)
    /// The code's generation the last frame was encoded with (under `drawing`).
    private var encodedCode = 0
    /// Frames drawn, for tests and the probe: this renderer's, and every renderer's.
    let frames = Atomic(0)
    static let allFrames = Atomic(0)

    /// Below this many pixels of sheen movement a frame is not drawn while the sheen moves; once
    /// nothing has been drawn for `settleTime`, it must move `stillPixels` to start again. A phone
    /// lying on a table reads a few thousandths of a radian of noise: a pixel or three of sheen.
    static let movingPixels: Float = 0.25
    static let stillPixels: Float = 4
    static let settleTime: Double = 0.25
    /// The display link stops this long after the last frame it had to draw.
    static let idleStop: CFTimeInterval = 0.5
    /// The motion samples' interval: draws lag this much behind the newest so every frame lies
    /// between two samples.
    static let sampleLag: Double = 1.0 / 30

    init(kit: PaperCardKit) {
        self.kit = kit
        super.init()
        layer.device = kit.device
        layer.pixelFormat = .bgra8Unorm
        layer.colorspace = SplashColor.space
        layer.isOpaque = false
        layer.framebufferOnly = true
        layer.maximumDrawableCount = 2
        layer.isHidden = true
    }

    var art: PaperCardArt? { artBox.withLock { $0 } }

    /// New pictures (or none). Takes effect on the next frame.
    func setArt(_ art: PaperCardArt?) {
        artBox.withLock { $0 = art }
        update { $0.dirty = true }
    }

    /// Changes what is drawn and wakes the render thread. Any thread.
    func update(_ change: (inout PaperCardState) -> Void) {
        state.withLock { change(&$0) }
        wake()
    }

    func read<T>(_ body: (PaperCardState) -> T) -> T { state.withLock { body($0) } }

    /// The back's code: a picture and its place on the back (points), fading in from `fadeFrom`
    /// (nil: at once). Nil clears it. Any thread.
    func setCode(_ texture: MTLTexture?, rect: CGRect = .zero, fadeFrom: Double? = nil) {
        // Never waits for a frame being drawn (the main thread calls this in a turn): a frame
        // encoded with the code before this one is encoded again before it is committed, so no
        // frame committed after this returns has the old code.
        code.withLock { $0 = Code(texture: texture, rect: rect, fadeFrom: fadeFrom, generation: $0.generation + 1) }
        update {
            $0.dirty = true
            if texture != nil { $0.codeAwaited = nil }
        }
    }

    /// Whether the back has a code to show.
    var hasCode: Bool { code.withLock { $0.texture != nil } }

    /// The angle a turn waiting for the code holds at: just short of edge-on, on the front's side
    /// of `angle`, coming from `previous`.
    static func held(_ angle: Double, from previous: Double) -> Double {
        let boundary = angle > previous
            ? ((angle - 90) / 180).rounded(.down) * 180 + 90
            : ((angle - 90) / 180).rounded(.up) * 180 + 90
        return angle > previous ? boundary - 2 : boundary + 2
    }

    /// How much of the code shows at `time`, 0 to 1 (0 without one).
    func codeShare(at time: Double) -> Float {
        code.withLock { c in
            guard c.texture != nil else { return 0 }
            guard let from = c.fadeFrom else { return 1 }
            return Float(min(max((time - from) / Self.codeFade, 0), 1))
        }
    }

    /// A new tilt sample (motion queue). Wakes the thread only when it moves the sheen.
    func tilt(_ value: SIMD2<Float>, at time: Double) {
        let moved = state.withLock { s -> Bool in
            s.tilt = (s.tilt.latest, (time, value))
            // Only a hand's movement wakes the link: a phone lying still sends noise.
            guard simd_length(value - s.wokenTilt) > Self.wakeTilt else { return false }
            s.wokenTilt = value
            return true
        }
        if moved { wake() }
    }

    /// How far the tilt must move (of its -1...1 range) to wake the link: about 4 pixels of sheen
    /// on a phone's card.
    static let wakeTilt: Float = 0.006

    /// The next turn's first frame is reported to `onFirstFrame`.
    func noteTurnStart() {
        firstFramePending.store(true, ordering: .relaxed)
        #if DEBUG
        lateFrames.store(Self.debugLateFrames, ordering: .relaxed)
        #endif
    }
    #if DEBUG
    /// Tests: the renderer skips this many refreshes at the start of each turn (`-PlainCardLateFrames`).
    static let debugLateFrames: Int = {
        let a = ProcessInfo.processInfo.arguments
        guard let i = a.firstIndex(of: "-PlainCardLateFrames"), i + 1 < a.count else { return 0 }
        return Int(a[i + 1]) ?? 0
    }()
    private let lateFrames = Atomic(0)
    /// Tests that time a turn's first frame drawn on the main thread, and its waits (the way
    /// before 2026-12-16).
    static let debugWaitingFirstFrame = ProcessInfo.processInfo.arguments.contains("-PlainCardWaitingFirstFrame")
    /// The waits of the last first frame drawn on the main thread, in ms.
    nonisolated(unsafe) static var debugWaits = ""
    #endif

    // MARK: Thread

    /// Starts the render thread (it sleeps until woken). Main thread, once.
    func start() {
        let thread = Thread { [self] in self.run() }
        thread.name = "PlainPassportCard"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// Stops the thread and frees the targets; nothing is drawn after. Any thread.
    func stop() {
        wanted.store(false, ordering: .relaxed)
        // No frame in flight once this returns: what is committed is handed to the GPU.
        drawing.lock()
        lastCommit?.waitUntilScheduled()
        lastCommit = nil
        drawing.unlock()
        loop.withLock { loop in
            guard let loop else { return }
            CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { CFRunLoopStop(loop) }
            CFRunLoopWakeUp(loop)
        }
    }

    private func wake() {
        loop.withLock { loop in
            guard let loop else { return }
            CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { [self] in self.link?.isPaused = false }
            CFRunLoopWakeUp(loop)
        }
    }

    private func run() {
        // A port keeps the run loop waiting while no display link is attached.
        RunLoop.current.add(NSMachPort(), forMode: .default)
        loop.withLock { $0 = CFRunLoopGetCurrent() }
        // A link asked for before the thread was there.
        applyLink()
        while wanted.load(ordering: .relaxed) {
            _ = RunLoop.current.run(mode: .default, before: .distantFuture)
        }
        loop.withLock { $0 = nil }
        link?.invalidate()
        link = nil
        linkActive.store(false, ordering: .relaxed)
        msaa = nil
        depth = nil
    }

    /// The app is leaving the foreground (main thread): the link goes, and once this returns no
    /// frame is being encoded or committed. iOS ends an app that uses the GPU in the background.
    @MainActor
    func suspend() {
        suspended.store(true, ordering: .relaxed)
        setLinked(false, wait: true)
        drawing.lock()
        // What is already committed is handed to the GPU before the app leaves the foreground.
        lastCommit?.waitUntilScheduled()
        lastCommit = nil
        drawing.unlock()
    }

    /// Back in the foreground: a layer on screen is drawn again (a turn cut off lands at once).
    @MainActor
    func resume() {
        guard suspended.exchange(false, ordering: .relaxed) else { return }
        guard !layer.isHidden else { return }
        state.withLock { $0.dirty = true }
        setLinked(true)
    }

    /// Attaches or removes the display link, on the render thread. A layer a display link drives
    /// gives no drawable to anyone else, so the main thread's first frame needs it gone (the
    /// splash's order: first frame, then the link). `wait`: returns once done (at most 0.1 s).
    /// Returns whether no display link drives the layer now (true once a removal is confirmed; a
    /// removal that did not confirm in 0.1 s returns false, and nothing may take a drawable then).
    @discardableResult
    func setLinked(_ on: Bool, wait: Bool = false) -> Bool {
        // Kept until the render thread is there to act on it.
        linkWanted.store(on, ordering: .relaxed)
        let done = DispatchSemaphore(value: 0)
        let queued = loop.withLock { loop -> Bool in
            guard let loop else { return false }
            CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { [self] in
                self.applyLink()
                done.signal()
            }
            CFRunLoopWakeUp(loop)
            return true
        }
        // Gone only once the render thread has acted on it (or there is no thread yet, and so no
        // link): a timeout is no answer.
        var acknowledged = !queued
        if queued, wait { acknowledged = done.wait(timeout: .now() + 0.1) == .success }
        return acknowledged && !linkActive.load(ordering: .relaxed)
    }

    /// The render thread makes the link what `linkWanted` says.
    private func applyLink() {
        let on = linkWanted.load(ordering: .relaxed)
        if on, link == nil, wanted.load(ordering: .relaxed), !suspended.load(ordering: .relaxed) {
            let link = CAMetalDisplayLink(metalLayer: layer)
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            // A finger's turn shows on the next refresh, not the one after.
            link.preferredFrameLatency = 1
            link.delegate = self
            // Running from the start (a turn may be under way); with nothing to draw it pauses
            // itself after `idleStop`.
            link.isPaused = false
            link.add(to: .current, forMode: .default)
            self.link = link
            linkActive.store(true, ordering: .relaxed)
        } else if !on || suspended.load(ordering: .relaxed), let link {
            link.invalidate()
            self.link = nil
            linkActive.store(false, ordering: .relaxed)
        }
    }

    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        guard wanted.load(ordering: .relaxed) else { return }
        // The main thread is presenting a first frame with its transaction: that one is on its way.
        guard !layer.presentsWithTransaction, !suspended.load(ordering: .relaxed) else { return }
        drawing.lock()
        defer { drawing.unlock() }
        // Checked again under the lock: suspension and stopping take it before they return.
        guard wanted.load(ordering: .relaxed), !suspended.load(ordering: .relaxed) else { return }
        #if DEBUG
        if lateFrames.load(ordering: .relaxed) > 0 { lateFrames.subtract(1, ordering: .relaxed); return }
        #endif
        let now = update.targetPresentationTimestamp
        guard let frame = frame(at: now) else {
            // Nothing new to show: stop once that has lasted.
            if idleSince == nil { idleSince = now }
            if let idle = idleSince, now - idle > Self.idleStop { link.isPaused = true; idleSince = nil }
            return
        }
        idleSince = nil
        // Committed only with the code it was encoded with still the current one, checked and
        // committed under the code's lock (`setCode` never waits for a frame, only for a commit):
        // a code changed meanwhile is encoded again.
        var committed: MTLCommandBuffer?
        for _ in 0..<3 {
            guard let cb = encode(frame, into: update.drawable.texture) else { return }
            let used = encodedCode
            let ok = code.withLock { c -> Bool in
                guard c.generation == used else { return false }
                cb.present(update.drawable)
                cb.commit()
                return true
            }
            if ok { committed = cb; break }
        }
        guard let cb = committed else { state.withLock { $0.dirty = true }; return }
        lastCommit = cb
        frames.add(1, ordering: .relaxed)
        Self.allFrames.add(1, ordering: .relaxed)
        if firstFramePending.exchange(false, ordering: .relaxed), let report = onFirstFrame {
            DispatchQueue.main.async { MainActor.assumeIsolated { report(now) } }
        }
        if let landed = frame.landed, let report = onLanded {
            DispatchQueue.main.async { MainActor.assumeIsolated { report(landed) } }
        }
    }

    // MARK: Frames

    struct Frame {
        var angle: Double
        var tilt: SIMD2<Float>
        var quiet: Bool
        /// How grey, 0 to 1 (the quiet state's crossfade).
        var grey: Float = 0
        var landed: Double?
        var codeShare: Float = 0
    }

    /// What to draw at `time`, or nil when the screen already shows it.
    func frame(at time: Double) -> Frame? {
        guard let art else { return nil }
        let p = art.pictures
        return state.withLock { s -> Frame? in
            var landed: Double?
            var angle: Double
            let previous = s.shown.angle
            let waiting = s.codeAwaited.map { time < $0 } ?? false
            if !waiting { s.codeAwaited = nil }
            switch s.drive {
            case let .rest(a): angle = a
            case let .drag(a): angle = a
            case var .spring(spring):
                var rebased = false
                if s.springUndrawn {
                    s.springUndrawn = false
                    // The renderer came late to this spring: it starts one refresh in, not where
                    // the clock has run to.
                    if time - spring.start > 2.5 / 60 { spring.start = time - 1.0 / 60; s.drive = .spring(spring); rebased = true }
                }
                if waiting, !rebased, !PaperCardMotion.frontIsUp(spring.value(at: time)), let last = s.lastTime {
                    // The back would show without its code: the turn pauses where it is.
                    spring.start += time - last
                    s.drive = .spring(spring)
                }
                if spring.isSettled(at: time) {
                    angle = spring.target
                    landed = spring.target
                    s.drive = .rest(spring.target)
                    s.shown = (angle, 0)
                } else {
                    angle = spring.value(at: time)
                    s.shown = (angle, spring.velocity(at: time))
                }
            }
            var resting = false
            if case .rest = s.drive { resting = true }
            if waiting, !resting, !PaperCardMotion.frontIsUp(angle) {
                angle = Self.held(angle, from: previous)
                // What is on screen: a drag that catches it starts here.
                s.shown.angle = angle
            }
            if case .drag = s.drive { s.shown.angle = angle }
            s.lastTime = time
            // One sample behind the newest, on the clock the samples carry: between two of them.
            let tilt = Self.interpolated(s.tilt, at: CACurrentMediaTime() - Self.sampleLag)
            let sheenPx = SIMD2(Float(p.width) * 0.55 * tilt.x, Float(p.height) * 0.25 * tilt.y) * Float(p.scale)
            let frontShows = PaperCardMotion.frontIsUp(angle)
            // The code fading in on the back: every frame until it is whole.
            let fading = !frontShows && codeShare(at: time) < 1 && code.withLock { $0.texture != nil }
            let quietFading = time - s.quietSince < Self.quietFade
            defer { s.dirty = fading || quietFading }
            // Still or moving, judged from the anchor, not from the last frame (a frame drawn for
            // noise would keep a still phone "moving").
            if anchor == nil || simd_length(anchor!.sheen - sheenPx) >= Self.stillPixels { anchor = (sheenPx, time) }
            let moving = time - (anchor?.time ?? 0) <= Self.settleTime
            if !s.dirty, landed == nil, let last = lastDrawn, last.angle == angle, last.quiet == s.quiet {
                let changed = frontShows && p.showsSheen && moving && simd_length(last.sheen - sheenPx) >= Self.movingPixels
                if !changed { return nil }
            }
            lastDrawn = (angle, sheenPx, s.quiet, time)
            let fade = Float(min(max((time - s.quietSince) / Self.quietFade, 0), 1))
            return Frame(angle: angle, tilt: tilt, quiet: s.quiet, grey: s.quiet ? fade : 1 - fade, landed: landed,
                         codeShare: codeShare(at: time))
        }
    }

    static func interpolated(_ t: (previous: (Double, SIMD2<Float>), latest: (Double, SIMD2<Float>)), at time: Double) -> SIMD2<Float> {
        let (t0, v0) = t.previous, (t1, v1) = t.latest
        guard t1 > t0 else { return v1 }
        let k = Float(min(max((time - t0) / (t1 - t0), 0), 1))
        return v0 + (v1 - v0) * k
    }

    /// The uniforms for a frame of `art` at `angle` degrees.
    static func uniforms(_ p: PaperCardPictures, layerSize: CGSize, angle: Double, tilt: SIMD2<Float>, quiet: Bool,
                         grey: Float? = nil, codeRect: CGRect = .zero, codeShare: Float = 0) -> PaperCardUniforms {
        let w = Float(p.width), h = Float(p.height)
        let a = angle * .pi / 180
        let c = Float(cos(a)), s = Float(sin(a))
        let thickness = w * Float(PaperCardLook.thickness)
        let eye = max(w, h) / Float(PaperCardLook.perspective)
        let bow = w * Float(PaperCardLook.bow) * abs(s)
        // The sheen: where the live card's overlay puts its band for this tilt.
        let band = SIMD2(w / 2 + w * (0.05 + 0.55 * tilt.x), h / 2 + h * 0.25 * tilt.y)
        let inverse = -Float(PaperCardLook.sheenAngle) * .pi / 180
        // The two faces' shadows cross over the middle of the turn.
        let backShare = Float(SplashTimeline.smooth((1 - Double(c)) / 2 * 3 - 1))
        return PaperCardUniforms(
            view: SIMD4(Float(layerSize.width), Float(layerSize.height), eye, Float(PaperCardLook.lightShare)),
            card: SIMD4(w, h, thickness, bow),
            // Pushed back as it turns, so its near edge never rises far past where the card lay (the
            // sheet's header above it would cut it), and the face up at rest lies on the screen.
            turn: SIMD4(c, s, 0.5 * thickness * abs(c) + Float(PaperCardLook.recede) * w / 2 * abs(s), 0),
            sheen0: SIMD4(band.x, band.y, cos(inverse), sin(inverse)),
            sheen1: SIMD4(Float(PaperCardLook.bandWidth) * w, 2 * h, p.showsSheen ? 1 : 0, p.sheenMode),
            glint: SIMD4(Float(PaperCardLook.glintWidth) * w, 0, 0, 0),
            ground: SIMD4(p.ground, grey ?? (quiet ? 1 : 0)),
            edge: SIMD4(p.edge, 0),
            shadowFront: SIMD4(p.shadowFrontColor, 0),
            shadowBack: SIMD4(p.shadowBackColor, backShare),
            shadow: SIMD4(Float(p.shadowMargin), Float(PaperCardLook.shadowFall), Float(PaperCardLook.hover), 0),
            codeRect: SIMD4(Float(codeRect.minX), Float(codeRect.minY), Float(codeRect.width), Float(codeRect.height)),
            code: SIMD4(codeShare, 0, 0, 0)
        )
    }

    private func encode(_ frame: Frame, into target: MTLTexture) -> MTLCommandBuffer? {
        guard let art, let cb = kit.queue.makeCommandBuffer() else { return nil }
        if msaa?.width != target.width || msaa?.height != target.height {
            msaa = PaperMetal.multisampleTarget(device: kit.device, .bgra8Unorm, like: target)
            depth = PaperMetal.multisampleTarget(device: kit.device, .depth32Float, like: target)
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
        let size = CGSize(width: CGFloat(target.width) / art.pictures.scale, height: CGFloat(target.height) / art.pictures.scale)
        let (codeTexture, codeRect, generation) = code.withLock { ($0.texture, $0.rect, $0.generation) }
        encodedCode = generation
        var u = Self.uniforms(art.pictures, layerSize: size, angle: frame.angle, tilt: frame.tilt, quiet: frame.quiet,
                              grey: frame.grey, codeRect: codeRect, codeShare: frame.codeShare)
        let stride = MemoryLayout<PaperCardUniforms>.stride
        enc.setCullMode(.none)
        enc.setVertexBytes(&u, length: stride, index: 0)
        enc.setFragmentBytes(&u, length: stride, index: 0)
        enc.setFragmentSamplerState(kit.smooth, index: 0)
        enc.setFragmentSamplerState(kit.blur, index: 1)

        enc.setRenderPipelineState(kit.shadow)
        enc.setDepthStencilState(kit.shadowDepth)
        enc.setFragmentTexture(art.shadowFront, index: 0)
        enc.setFragmentTexture(art.shadowBack, index: 1)
        enc.drawIndexedPrimitives(type: .triangle, indexCount: kit.shadowIndexCount, indexType: .uint16,
                                  indexBuffer: kit.shadowIndices, indexBufferOffset: 0)

        enc.setDepthStencilState(kit.faceDepth)
        if abs(sin(frame.angle * .pi / 180)) > 0.0001 {
            // The edge shows only while the card is turned.
            enc.setRenderPipelineState(kit.edge)
            enc.setVertexBuffer(art.outline, offset: 0, index: 1)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: art.outlineCount * 2)
        }
        enc.setRenderPipelineState(kit.face)
        enc.setFragmentTexture(art.front, index: 0)
        enc.setFragmentTexture(art.ink, index: 1)
        enc.setFragmentTexture(art.sheen, index: 2)
        enc.setFragmentTexture(art.back, index: 3)
        enc.setFragmentTexture(codeTexture ?? kit.noCode, index: 4)
        enc.setFragmentTexture(art.glint, index: 5)
        enc.drawIndexedPrimitives(type: .triangle, indexCount: kit.faceIndexCount, indexType: .uint16,
                                  indexBuffer: kit.faceIndices, indexBufferOffset: 0, instanceCount: 2)
        enc.endEncoding()
        return cb
    }

    /// Draws the current state now and schedules it, for the main thread to present with its
    /// transaction (the swap from the live view). Main thread, while the render thread's link is
    /// paused or before it starts. False when there was nothing to draw with.
    /// `ahead`: the frame shows on the next refresh, so it is drawn for then (a turn's first frame
    /// is never its resting angle again).
    @MainActor
    func presentFirstFrame(ahead: Double = 0) -> Bool {
        guard art != nil, !suspended.load(ordering: .relaxed) else { return false }
        let t0 = CACurrentMediaTime()
        guard setLinked(false, wait: true) else {
            setLinked(true)
            return false
        }
        let t1 = CACurrentMediaTime()
        drawing.lock()
        defer { drawing.unlock() }
        let t2 = CACurrentMediaTime()
        layer.presentsWithTransaction = true
        state.withLock { $0.dirty = true }
        lastDrawn = nil
        guard let frame = frame(at: CACurrentMediaTime() + ahead), let drawable = layer.nextDrawable(),
              let first = encode(frame, into: drawable.texture) else {
            layer.presentsWithTransaction = false
            state.withLock { $0.dirty = true }
            setLinked(true)
            return false
        }
        let t3 = CACurrentMediaTime()
        var cb = first
        var ok = false
        for _ in 0..<3 {
            let used = encodedCode
            ok = code.withLock { c -> Bool in
                guard c.generation == used else { return false }
                cb.commit()
                return true
            }
            if ok { break }
            guard let again = encode(frame, into: drawable.texture) else { break }
            cb = again
        }
        guard ok else {
            layer.presentsWithTransaction = false
            state.withLock { $0.dirty = true }
            setLinked(true)
            return false
        }
        cb.waitUntilScheduled()
        let t4 = CACurrentMediaTime()
        #if DEBUG
        Self.debugWaits = String(format: " waitLinkMs=%.1f waitLockMs=%.1f drawableEncodeMs=%.1f waitScheduledMs=%.1f",
                                 (t1 - t0) * 1000, (t2 - t1) * 1000, (t3 - t2) * 1000, (t4 - t3) * 1000)
        #endif
        lastCommit = cb
        drawable.present()
        frames.add(1, ordering: .relaxed)
        Self.allFrames.add(1, ordering: .relaxed)
        DispatchQueue.main.async { [self] in
            self.layer.presentsWithTransaction = false
            self.setLinked(true)
        }
        return true
    }

    /// A turn's first frame. The main thread never waits for the renderer in a turn: the display
    /// link, running since the finger came down, draws it on the next refresh, and the card on
    /// screen stays as it is until then (no moment with no card, nor two). False: nothing drawn here.
    @MainActor
    func turnFirstFrame(ahead: Double) -> Bool {
        #if DEBUG
        if Self.debugWaitingFirstFrame { return presentFirstFrame(ahead: ahead) }
        #endif
        state.withLock { $0.dirty = true }
        wake()
        return false
    }
}

/// The card's look in the turn (docs/decisions.md, "Passport: the card turns as paper").
nonisolated enum PaperCardLook {
    /// An ID-1 card's thickness for its width (0.76 mm on 85.6 mm).
    static let thickness = 0.76 / 85.6
    /// The eye's distance as a share of the card's longer side: today's `rotation3DEffect` perspective.
    static let perspective = 0.45
    /// The most the middle stands off the long edges mid-turn, as a share of the width (about 1 pt).
    static let bow = 0.003
    /// How high the card floats over the page, and how far its shadow falls per point it rises
    /// (points): the live card's shadow sits 6 pt below it, as if it floated 48 pt up under a light
    /// above and in front.
    static let hover = 48.0
    static let shadowFall = 6.0 / 48.0
    /// How much of the paper light's swing the card takes: a card turned 60 degrees from the light
    /// would fall to 65% under the whole of it, muddy for a card held in the hand; at half it falls to
    /// 82%. The light's direction and model are the splash's.
    static let lightShare = 0.5
    /// How far the card moves back as it turns, as a share of the near edge's rise: 0.6 leaves a
    /// tenth of the perspective's growth (about 10 pt on a 354 pt card), the turn still reads in depth.
    static let recede = 0.6
    /// The light's band and glint widths, as shares of the card's width (the live card's,
    /// `PassportCardLight`).
    static let bandWidth = 1.1
    static let glintWidth = 0.16
    /// The sheen band's slant, as the live card's.
    static let sheenAngle = 24.0
}
#endif
