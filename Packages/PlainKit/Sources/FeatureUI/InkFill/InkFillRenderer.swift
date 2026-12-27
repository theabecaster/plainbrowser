#if canImport(UIKit)
import BrowserCore
import DesignSystem
import Metal
import os
import QuartzCore
import Synchronization
import UIKit
import simd

/// What the ink's surface needs on the GPU: one pipeline, no texture, no buffer. Made off the main thread
/// at a quiet moment or as a press that may change the mode begins; let go on a memory warning and in the background.
///
/// `@unchecked Sendable`: `let`s set in `init`; Metal's objects are thread-safe.
nonisolated final class InkFillKit: @unchecked Sendable {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let surface: MTLRenderPipelineState

    /// `mayDraw`: asked before the one draw here; no GPU work in the background.
    init(cacheDirectory: URL?, mayDraw: () -> Bool = { true }) throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw SplashError(description: "no Metal device")
        }
        self.device = device
        self.queue = queue
        let url = cacheDirectory.map {
            SplashPipelineCache.archiveURL(kind: "ink", shaderSource: inkFillShaderSource, device: device, sampleCount: 1, directory: $0)
        }
        let archive = url.flatMap { SplashPipelineCache.loadArchive(device: device, url: $0) }
        let library = try device.makeLibrary(source: inkFillShaderSource, options: nil)
        // One sample, no depth: the edge is worked out, not sampled. No blending: each pixel is written once.
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: "ink_vertex")
        d.fragmentFunction = library.makeFunction(name: "ink_fragment")
        d.colorAttachments[0].pixelFormat = .bgra8Unorm
        let (state, hit) = try SplashPipelineCache.makePipeline(device: device, descriptor: d, archive: archive)
        surface = state
        if mayDraw() { warmUp() }
        if !hit, let url { SplashPipelineCache.saveAsync(device: device, descriptors: [d], url: url, kind: "ink") }
    }

    /// A pipeline finishes compiling on its first use: here, not in the first frame of a tap.
    private func warmUp() {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 16, height: 16, mipmapped: false)
        d.usage = .renderTarget
        d.storageMode = .private
        guard let target = device.makeTexture(descriptor: d), let cb = queue.makeCommandBuffer() else { return }
        let move = InkFill.Move(from: 0.5, toPrivate: true, velocity: 0, start: 0)
        let grey = SIMD3<Float>(repeating: 0.5)
        encode(InkFill.uniforms(move, at: 0, look: .init(), size: CGSize(width: 16, height: 16), scale: 1, mirrored: false, colors: .init(ink: grey, light: grey)),
               into: target, with: cb)
        cb.commit()
        cb.waitUntilCompleted()
    }

    func encode(_ uniforms: InkFillUniforms, into target: MTLTexture, with cb: MTLCommandBuffer) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        // Every pixel is written.
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let enc = cb.makeRenderCommandEncoder(descriptor: pass) else { return }
        var u = uniforms
        enc.setRenderPipelineState(surface)
        enc.setFragmentBytes(&u, length: MemoryLayout<InkFillUniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    // MARK: Shared

    private struct Shared { var kit: InkFillKit?; var isBuilding = false; var isWatching = false; var isAway = false; var warnings = 0; var asked = 0 }
    /// Held only to look and to put it there, never while it is built: the main thread looks too.
    private static let shared = Mutex(Shared())
    static let logger = Logger(subsystem: "dev.abrahamgonzalez.plainbrowser", category: "ink")

    private static let builder = DispatchQueue(label: "plain.ink", qos: .utility)

    static var ready: InkFillKit? { shared.withLock { $0.kit } }

    /// How often it was asked for at once, by a press or a menu that may change the mode (tests).
    static var asked: Int { shared.withLock { $0.asked } }

    /// The app's own word for it, whichever notice was missed.
    static func note(isAway: Bool) { shared.withLock { $0.isAway = isAway } }

    /// A memory warning: let go now, and made again when it is over.
    static func drop(returnsAfter delay: TimeInterval) {
        shared.withLock { ($0.kit, $0.warnings) = (nil, $0.warnings + 1) }
        builder.asyncAfter(deadline: .now() + delay) { warm(.utility) }
    }

    /// Builds it off the main thread where it is not there. Cheap to repeat.
    static func warm(_ qos: DispatchQoS.QoSClass) {
        let (builds, watches, warnings) = shared.withLock { shared in
            if qos == .userInitiated { shared.asked += 1 }
            let builds = shared.kit == nil && !shared.isBuilding && !shared.isAway, watches = !shared.isWatching
            if builds { shared.isBuilding = true }
            shared.isWatching = true
            return (builds, watches, shared.warnings)
        }
        if watches {
            // Off the front it holds nothing, and it is there again before the first tap back.
            NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil) { _ in
                drop(returnsAfter: FixedChoices.inkReturns)
            }
            NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { _ in
                shared.withLock { ($0.kit, $0.isAway) = (nil, true) }
            }
            NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { _ in
                shared.withLock { $0.isAway = false }
                warm(.utility)
            }
        }
        // One at a quiet moment's pace is waited for now: a serial queue hurries what stands before this.
        guard builds else {
            if qos == .userInitiated, ready == nil { builder.async(qos: .userInitiated, flags: .enforceQoS) {} }
            return
        }
        builder.async(qos: DispatchQoS(qosClass: qos, relativePriority: 0), flags: .enforceQoS) {
            let begun = CACurrentMediaTime()
            let kit = try? InkFillKit(cacheDirectory: SplashDiskCache.directory(), mayDraw: { !shared.withLock { $0.isAway } })
            shared.withLock {
                // Not for an app that has left meanwhile, nor over a warning.
                if !$0.isAway, $0.warnings == warnings { $0.kit = kit }
                $0.isBuilding = false
            }
            logger.debug("ink kit: ready \(kit != nil, privacy: .public) in \((CACurrentMediaTime() - begun) * 1000, format: .fixed(precision: 1), privacy: .public) ms")
        }
    }
}

/// Draws the ink's surface into its band (`PaperLinkRenderer`). Where the band is on screen is not its
/// business: Core Animation carries it with the picture and the ink, so a late frame here only holds a
/// ripple still.
nonisolated final class InkFillRenderer: PaperLinkRenderer, @unchecked Sendable {
    /// Nothing under 120: with 80 allowed, the system took the whole screen down to it as the keyboard came,
    /// 0.35 s into the motion, on every change that opens search (test iPhone, 2026-12-26). Asked for by this
    /// link and the ink's own animations only, so it is gone with them. A 60 Hz screen runs at its own rate.
    static let frameRates = CAFrameRateRange(minimum: 120, maximum: 120, preferred: 120)

    private let kit: InkFillKit
    private let colors: InkFill.Colors
    private let look: InkFill.Look
    private let mirrored: Bool
    private let height: CGFloat
    private let move: Mutex<InkFill.Move>

    init(kit: InkFillKit, height: CGFloat, scale: CGFloat, colors: InkFill.Colors, look: InkFill.Look, mirrored: Bool, move: InkFill.Move) {
        self.kit = kit
        self.height = height
        self.colors = colors
        self.look = look
        self.mirrored = mirrored
        self.move = Mutex(move)
        super.init(device: kit.device, queue: kit.queue, scale: scale, name: "PlainInkFill", frameRates: Self.frameRates)
    }

    func set(_ move: InkFill.Move) { self.move.withLock { $0 = move } }

    /// The surface as it stands at the start, on the main thread, in the transaction that puts the band on the
    /// screen: the link's first frame comes a frame or two after it, and the band's ends must not show.
    @MainActor func drawFirst() {
        layer.presentsWithTransaction = true
        defer { layer.presentsWithTransaction = false }
        autoreleasepool {
            guard let drawable = layer.nextDrawable(), let cb = kit.queue.makeCommandBuffer() else { return }
            _ = draw(into: drawable.texture, at: move.withLock { $0.start }, with: cb)
            cb.commit()
            cb.waitUntilScheduled()
            drawable.present()
        }
    }

    override func draw(into target: MTLTexture, at time: Double, with cb: MTLCommandBuffer) -> Bool {
        let move = move.withLock { $0 }
        kit.encode(
            InkFill.uniforms(move, at: time, look: look, size: CGSize(width: CGFloat(target.width) / scale, height: height), scale: scale, mirrored: mirrored, colors: colors),
            into: target, with: cb
        )
        return true
    }
}
#endif
