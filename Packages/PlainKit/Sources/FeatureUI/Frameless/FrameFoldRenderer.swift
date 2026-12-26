#if canImport(UIKit)
import BrowserCore
import DesignSystem
import Metal
import os
import PerfSignposts
import QuartzCore
import Synchronization
import UIKit
import simd

/// The paper's colors where the frame opens, and its grain: the app's own tile.
nonisolated struct FrameFoldLook: Hashable, Sendable {
    var sheet: PaperTexture.Sheet
    /// Increase Contrast and Reduce Transparency: the flat color, as every Paper surface.
    var isFlat: Bool

    /// 8-bit sRGB: the sheet, its underside (a shade off it, as the fold into private's) and the cut
    /// edge, which has to be told from a white page by day and a black one at night.
    var colors: (ground: UInt32, under: UInt32, edge: UInt32) {
        switch sheet {
        case .day: (0xFFF6E6, 0xF0E2C8, 0xE2D1B0)
        case .night: (0x0A2133, 0x10293C, 0x7D8A90)
        case .coal: (0x121212, 0x303030, 0x8C8C8C)
        }
    }

    static func rgb(_ hex: UInt32) -> SIMD3<Float> {
        SIMD3(Float(hex >> 16 & 0xFF), Float(hex >> 8 & 0xFF), Float(hex & 0xFF)) / 255
    }
}

/// The paper made for one look: the shared kit and that look's grain (256 KB), which goes with it. A
/// preparation nobody waits for any more drops it as it ends.
///
/// `@unchecked Sendable`: `let`s, and Metal's textures are thread-safe.
nonisolated final class FrameFoldPaper: @unchecked Sendable {
    let kit: FrameFoldKit
    let look: FrameFoldLook
    let grain: MTLTexture

    init(kit: FrameFoldKit, look: FrameFoldLook, grain: MTLTexture) {
        (self.kit, self.look, self.grain) = (kit, look, grain)
    }
}

/// What every frame needs that no window and no look changes: two pipelines and the grid. Made
/// off the main thread for the first push, from the parts the splash and the Passport card share
/// (`PaperMetal`).
///
/// `@unchecked Sendable`: `let`s set in `init`; Metal's objects are thread-safe.
nonisolated final class FrameFoldKit: @unchecked Sendable {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let paper: MTLRenderPipelineState
    let shade: MTLRenderPipelineState
    let paperDepth: MTLDepthStencilState
    let shadeDepth: MTLDepthStencilState
    let tiled: MTLSamplerState
    let indices: MTLBuffer
    let indexCount: Int

    init() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw SplashError(description: "no Metal device")
        }
        self.device = device
        self.queue = queue
        var source = frameFoldShaderSource
        #if DEBUG
        if let salt = Self.debugCold.withLock({ $0.salt }) { source += "\n// " + salt }
        #endif
        let library = try device.makeLibrary(source: source, options: nil)
        paper = try PaperMetal.pipeline(device: device, library: library, vertex: "paper_vertex", fragment: "paper_fragment", archive: nil).0
        shade = try PaperMetal.pipeline(device: device, library: library, vertex: "shade_vertex", fragment: "shade_fragment", archive: nil).0
        paperDepth = try PaperMetal.depthState(device: device, .less, write: true)
        shadeDepth = try PaperMetal.depthState(device: device, .always, write: false)
        tiled = try PaperMetal.sampler(device: device, .linear, .repeat)
        let grid = PaperMetal.gridIndices(columns: FrameFoldMesh.columns, rows: FrameFoldMesh.rows)
        guard let buffer = device.makeBuffer(bytes: grid, length: grid.count * MemoryLayout<UInt16>.stride, options: .storageModeShared) else {
            throw SplashError(description: "no index buffer")
        }
        indices = buffer
        indexCount = grid.count
    }

    /// Makes `look`'s tile and draws one tiny frame with it: Metal finishes a pipeline on its first
    /// use, which must not be the tap's.
    private func grain(for look: FrameFoldLook) throws -> MTLTexture {
        let side = look.isFlat ? 1 : PaperTexture.side
        var pixels = look.isFlat ? [UInt8](repeating: 255, count: 4) : PaperTexture.pixels(look.sheet)
        if look.isFlat {
            let c = look.colors.ground
            pixels = [UInt8(c >> 16 & 0xFF), UInt8(c >> 8 & 0xFF), UInt8(c & 0xFF), 255]
        }
        let texture = try PaperMetal.texture(bytes: pixels, width: side, height: side, bytesPerRow: side * 4, format: .rgba8Unorm, device: device, queue: queue)
        func target(_ format: MTLPixelFormat, samples: Int) -> MTLTexture? {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: 64, height: 64, mipmapped: false)
            d.textureType = samples > 1 ? .type2DMultisample : .type2D
            d.sampleCount = samples
            d.usage = .renderTarget
            d.storageMode = .private
            return device.makeTexture(descriptor: d)
        }
        if let color = target(.bgra8Unorm, samples: SplashKit.sampleCount), let resolve = target(.bgra8Unorm, samples: 1),
           let depth = target(.depth32Float, samples: SplashKit.sampleCount), let cb = queue.makeCommandBuffer() {
            encode(FrameFoldRenderer.uniforms(look, size: CGSize(width: 390, height: 844), scale: 3, progress: 0.4),
                   grain: texture, color: color, depth: depth, into: resolve, with: cb)
            cb.commit()
            cb.waitUntilCompleted()
        }
        return texture
    }

    func encode(_ uniforms: FrameFoldUniforms, grain: MTLTexture, color: MTLTexture, depth: MTLTexture, into target: MTLTexture,
                with cb: MTLCommandBuffer) {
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
        defer { enc.endEncoding() }
        guard uniforms.paper.w > 0 else { return }
        var u = uniforms
        let stride = MemoryLayout<FrameFoldUniforms>.stride
        enc.setCullMode(.none)
        enc.setVertexBytes(&u, length: stride, index: 0)
        enc.setFragmentBytes(&u, length: stride, index: 0)
        enc.setRenderPipelineState(shade)
        enc.setDepthStencilState(shadeDepth)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: 4)
        enc.setRenderPipelineState(paper)
        enc.setDepthStencilState(paperDepth)
        enc.setFragmentTexture(grain, index: 0)
        enc.setFragmentSamplerState(tiled, index: 0)
        enc.drawIndexedPrimitives(type: .triangle, indexCount: indexCount, indexType: .uint16, indexBuffer: indices, indexBufferOffset: 0, instanceCount: 8)
    }

    private static let shared = Mutex<FrameFoldKit?>(nil)

    #if DEBUG
    /// `salt`: a shader Metal has not compiled before, as after a first install (`-PlainPaperCold`). `takes`: the
    /// paper is made at the push only and takes so many seconds, so the push beats it (`-PlainPaperTakes <seconds>`).
    struct DebugCold {
        var salt: String?
        var takes = 0.0
    }

    /// The arguments work in isolated runs only.
    static let debugCold = Mutex<DebugCold>({
        let arguments = ProcessInfo.processInfo.arguments
        guard TestIsolation.isActive else { return DebugCold() }
        let at = arguments.firstIndex(of: "-PlainPaperTakes").map { $0 + 1 }
        return DebugCold(
            salt: arguments.contains("-PlainPaperCold") ? UUID().uuidString : nil,
            takes: at.flatMap { arguments.indices.contains($0) ? Double(arguments[$0]) : nil } ?? 0
        )
    }())

    static var debugMakesAtPush: Bool { debugCold.withLock { $0.takes > 0 } }

    static func debugForget() {
        debugCold.withLock { $0 = DebugCold(salt: UUID().uuidString) }
        shared.withLock { $0 = nil }
    }
    #endif

    static let logger = Logger(subsystem: "dev.abrahamgonzalez.plainbrowser", category: "frameless")

    /// The paper of `look`, made off the main thread and ahead of the page's own idle work, at a quiet
    /// moment too: it lets go in a moment, and a shader's first compile starved for many seconds at a low priority. Nil where there is no Metal.
    static func load(_ look: FrameFoldLook) async -> FrameFoldPaper? {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
                let interval = Signposts.signposter.beginInterval(Signposts.framelessFoldKit), begun = CACurrentMediaTime()
                let kit = shared.withLock { kit -> FrameFoldKit? in
                    if kit == nil { kit = try? FrameFoldKit() }
                    return kit
                }
                let paper = kit.flatMap { kit in (try? kit.grain(for: look)).map { FrameFoldPaper(kit: kit, look: look, grain: $0) } }
                Signposts.signposter.endInterval(Signposts.framelessFoldKit, interval)
                logger.debug("fold kit: ready \(paper != nil, privacy: .public) in \((CACurrentMediaTime() - begun) * 1000, format: .fixed(precision: 1), privacy: .public) ms")
                #if DEBUG
                Thread.sleep(forTimeInterval: max(0, begun + debugCold.withLock { $0.takes } - CACurrentMediaTime()))
                #endif
                done.resume(returning: paper)
            }
        }
    }
}

/// Draws the frame into its own layer from its own thread, at the time each frame will be seen, so the
/// shell's work in the tap's turn (bars, a sidebar, a layout) holds none of it back. Lives for one
/// motion: made at its start, stopped at rest, its drawables gone with it.
///
/// The link, the targets and the last frame belong to the render thread, which holds the renderer until it
/// has cleaned up after itself: nobody waits for it.
nonisolated final class FrameFoldRenderer: NSObject, CAMetalDisplayLinkDelegate, @unchecked Sendable {
    enum Drive: Sendable {
        /// Under a finger.
        case held(Double)
        case move(FrameFold.Move)
    }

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
        /// The slowest frame on the GPU.
        var gpuMost = 0.0
    }

    let layer = CAMetalLayer()
    private let kit: FrameFoldKit
    private let look: FrameFoldLook
    private let grain: MTLTexture
    private let scale: Double
    private let drive: Mutex<Drive>
    private let recorded = Mutex(Record())
    private let wanted = Atomic(true)
    private let loop = Mutex<CFRunLoop?>(nil)
    private var color: MTLTexture?
    private var depth: MTLTexture?
    private var lastCommit: MTLCommandBuffer?

    init(paper: FrameFoldPaper, scale: CGFloat, drive: Drive) {
        kit = paper.kit
        look = paper.look
        grain = paper.grain
        self.scale = Double(scale)
        self.drive = Mutex(drive)
        super.init()
        layer.device = kit.device
        layer.pixelFormat = .bgra8Unorm
        layer.colorspace = SplashColor.space
        layer.isOpaque = false
        layer.framebufferOnly = true
        // Three: with two, the way back missed two single frames on the test iPhone (120 Hz), always the
        // ones where the paper first shows.
        layer.maximumDrawableCount = 3
        layer.contentsScale = scale
    }

    var record: Record { recorded.withLock { $0 } }

    /// What to draw from the next frame on; a move starts the record again.
    func set(_ drive: Drive) {
        self.drive.withLock { $0 = drive }
        if case .move = drive { recorded.withLock { $0 = Record() } }
    }

    func start() {
        guard wanted.load(ordering: .relaxed) else { return }
        let thread = Thread { [self] in run() }
        thread.name = "PlainFrameFold"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// No new frame starts from here on. Returns at once: a frame being worked out ends on its own thread,
    /// into a layer its caller has taken off the screen.
    func stop() {
        wanted.store(false, ordering: .relaxed)
        loop.withLock { loop in
            guard let loop else { return }
            CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { CFRunLoopStop(loop) }
            CFRunLoopWakeUp(loop)
        }
    }

    private func run() {
        loop.withLock { $0 = CFRunLoopGetCurrent() }
        let link = makeLink()
        while wanted.load(ordering: .relaxed) {
            _ = RunLoop.current.run(mode: .default, before: .distantFuture)
        }
        loop.withLock { $0 = nil }
        link.invalidate()
        lastCommit?.waitUntilScheduled()
        lastCommit = nil
        color = nil
        depth = nil
    }

    private func makeLink() -> CAMetalDisplayLink {
        let link = CAMetalDisplayLink(metalLayer: layer)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        link.preferredFrameLatency = 1
        link.delegate = self
        link.add(to: .current, forMode: .default)
        return link
    }

    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        guard wanted.load(ordering: .relaxed) else { return }
        let begun = CACurrentMediaTime(), time = update.targetPresentationTimestamp
        let progress = switch drive.withLock({ $0 }) {
        case let .held(value): value
        case let .move(move): move.value(at: time)
        }
        let target = update.drawable.texture
        if color?.width != target.width || color?.height != target.height {
            color = PaperMetal.multisampleTarget(device: kit.device, .bgra8Unorm, like: target)
            depth = PaperMetal.multisampleTarget(device: kit.device, .depth32Float, like: target)
        }
        guard let color, let depth, let cb = kit.queue.makeCommandBuffer() else { return }
        let size = CGSize(width: Double(target.width) / scale, height: Double(target.height) / scale)
        kit.encode(Self.uniforms(look, size: size, scale: scale, progress: progress), grain: grain, color: color, depth: depth, into: target, with: cb)
        cb.present(update.drawable)
        cb.addCompletedHandler { [weak self] cb in
            let gpu = cb.gpuEndTime - cb.gpuStartTime
            self?.recorded.withLock { $0.gpuMost = max($0.gpuMost, gpu) }
        }
        cb.commit()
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

    static func uniforms(_ look: FrameFoldLook, size: CGSize, scale: Double, progress: Double) -> FrameFoldUniforms {
        let width = FrameFold.width(in: size)
        func side(_ side: FrameFold.Side) -> SIMD4<Float> {
            let pose = FrameFold.pose(side, at: progress)
            return SIMD4(Float(pose.angle), Float(pose.curl), Float(pose.bow), Float(pose.open))
        }
        let colors = look.colors, isDay = look.sheet == .day, isCoal = look.sheet == .coal
        return FrameFoldUniforms(
            // The eye stands as far back as over the cards' turn, so a tall window's ends do not fly at it.
            view: SIMD4(Float(size.width), Float(size.height), Float(max(size.width, size.height)) * 1.5, Float(scale)),
            // A stiff card, 1.4 pt thick: under a point it is a hairline once turned.
            paper: SIMD4(Float(width), Float(width) * 0.55, 1.4, Float(progress < 1 ? FrameFold.arrived(at: progress) : 0)),
            ground: SIMD4(FrameFoldLook.rgb(colors.ground), 0.6),
            under: SIMD4(FrameFoldLook.rgb(colors.under), look.isFlat ? 0 : isDay ? 2.5 : 1.5),
            edge: SIMD4(FrameFoldLook.rgb(colors.edge), isDay ? 0.5 : isCoal ? 0.2 : 0.1),
            shade: SIMD4(isDay ? 0.34 : 0.4, isDay ? 0.22 : 0.26, 1.5, 0.45),
            // Night's grain is a level or two of 255: under a moving light it takes more to be seen. Coal's is
            // stronger in the tile itself, and its light goes a little to white: black times any light stays black.
            tone: SIMD4(isDay ? 1 : isCoal ? 1.6 : 3, isDay ? 0 : isCoal ? 0.85 : 1, 0, 0),
            sides: (side(.top), side(.left), side(.right), side(.bottom))
        )
    }
}
#endif
