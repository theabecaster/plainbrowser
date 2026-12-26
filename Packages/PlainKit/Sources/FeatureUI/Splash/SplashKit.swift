#if canImport(Metal)
import Foundation
import Metal
import QuartzCore
import simd

nonisolated struct SplashError: Error, CustomStringConvertible {
    let description: String
}

/// What the dive needs that doesn't depend on the screen's size: device, compiled pipelines, the
/// splash's pictures as textures. Built once, off the main thread, as
/// the app launches.
///
/// `@unchecked Sendable`: every property is a `let` set in `init`, and the kit then moves from
/// the build queue to the renderer's builder to the render thread, one owner at a time. The
/// textures are only read; the Metal device, queue, pipeline and sampler
/// objects are thread-safe.
nonisolated final class SplashKit: @unchecked Sendable {
    static let sampleCount = 4

    let device: MTLDevice
    let queue: MTLCommandQueue
    let sheet: MTLRenderPipelineState
    let hole: MTLRenderPipelineState
    let smooth: MTLSamplerState
    let exact: MTLSamplerState
    let stretch: MTLSamplerState
    let art: SplashArt
    let mark: MTLTexture
    let field: MTLTexture
    let dawn: MTLTexture
    let grain: MTLTexture?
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
                kind: "dive", shaderSource: splashShaderSource, device: device, sampleCount: Self.sampleCount, depth: false, directory: $0
            )
        }
        let loadedArchive = archiveURL.flatMap { SplashPipelineCache.loadArchive(device: device, url: $0) }
        let libraryStart = CACurrentMediaTime()
        let library = try device.makeLibrary(source: splashShaderSource, options: nil)
        let libraryEnd = CACurrentMediaTime()
        func pipeline(_ vertex: String, _ fragment: String) throws -> (MTLRenderPipelineState, MTLRenderPipelineDescriptor, Bool) {
            try PaperMetal.pipeline(device: device, library: library, vertex: vertex, fragment: fragment, archive: loadedArchive, depth: false)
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

        func sampler(_ filter: MTLSamplerMinMagFilter, _ address: MTLSamplerAddressMode) throws -> MTLSamplerState {
            try PaperMetal.sampler(device: device, filter, address)
        }
        smooth = try sampler(.linear, .clampToZero)
        exact = try sampler(.nearest, .clampToZero)
        stretch = try sampler(.linear, .clampToEdge)

        guard let art = art() else { throw SplashError(description: "no splash pictures") }
        self.art = art
        mark = try Self.texture(art.mark, device: device, queue: queue)
        field = try Self.texture(art.field, device: device, queue: queue)
        dawn = try Self.texture(art.view, device: device, queue: queue)
        grain = try art.grain.map { try Self.texture($0, device: device, queue: queue) }

        // Not a reason to give up the dive: without its fold kit the fold plays in Core Animation.
        fold = wantsFold() ? foldArt.flatMap { draw in try? SplashFoldKit(device: device, queue: queue, art: draw, cacheDirectory: cacheDirectory) } : nil
        buildTime = CACurrentMediaTime() - start
    }

    /// One of the splash's pictures as a texture, read only by the shaders.
    static func texture(_ bitmap: SplashBitmap, device: MTLDevice, queue: MTLCommandQueue) throws -> MTLTexture {
        guard let bytes = bitmap.bytes else { throw SplashError(description: "no texture") }
        return try PaperMetal.texture(bytes: bytes, width: bitmap.width, height: bitmap.height, bytesPerRow: bitmap.bytesPerRow,
                                      device: device, queue: queue)
    }
}

/// The fold's part of the kit (`splashFoldShaderSource`): its pipelines and its pictures. Built with the
/// kit, off the main thread, for a splash that folds.
///
/// `@unchecked Sendable`: every property is a `let` set in `init` and only read after it.
nonisolated final class SplashFoldKit: @unchecked Sendable {
    let corner: MTLRenderPipelineState
    let cast: MTLRenderPipelineState
    let rest: MTLRenderPipelineState
    let base: MTLTexture
    let resting: MTLTexture
    let front: MTLTexture
    let archiveHit: Bool

    init(device: MTLDevice, queue: MTLCommandQueue, art draw: () -> SplashFoldArt?, cacheDirectory: URL? = nil) throws {
        let archiveURL = cacheDirectory.map {
            SplashPipelineCache.archiveURL(
                kind: "fold", shaderSource: splashFoldShaderSource, device: device, sampleCount: SplashKit.sampleCount, depth: false, directory: $0
            )
        }
        let loadedArchive = archiveURL.flatMap { SplashPipelineCache.loadArchive(device: device, url: $0) }
        let library = try device.makeLibrary(source: splashFoldShaderSource, options: nil)
        func pipeline(_ vertex: String, _ fragment: String) throws -> (MTLRenderPipelineState, MTLRenderPipelineDescriptor, Bool) {
            try PaperMetal.pipeline(device: device, library: library, vertex: vertex, fragment: fragment, archive: loadedArchive, depth: false)
        }
        let (cornerPipeline, cornerDesc, cornerHit) = try pipeline("corner_vertex", "corner_fragment")
        let (castPipeline, castDesc, castHit) = try pipeline("quad_vertex", "cast_fragment")
        let (restPipeline, restDesc, restHit) = try pipeline("quad_vertex", "rest_fragment")
        corner = cornerPipeline
        cast = castPipeline
        rest = restPipeline
        archiveHit = cornerHit && castHit && restHit
        if !archiveHit, let archiveURL {
            SplashPipelineCache.saveAsync(device: device, descriptors: [cornerDesc, castDesc, restDesc], url: archiveURL, kind: "fold")
        }
        guard let art = draw() else { throw SplashError(description: "no fold pictures") }
        base = try SplashKit.texture(art.base, device: device, queue: queue)
        resting = try SplashKit.texture(art.shadow, device: device, queue: queue)
        front = try SplashKit.texture(art.front, device: device, queue: queue)
    }
}

/// Draws one frame of the splash, the fold or the dive, into a texture. The renderer calls it for each
/// frame on its own thread; tests call it off screen, on a Mac too.
///
/// Not thread-safe: one thread at a time has it, as it has the renderer.
nonisolated final class SplashPainter {
    let kit: SplashKit
    let timeline: SplashTimeline
    private let fold: SplashFoldKit?
    /// It draws the fold before the dive.
    var folds: Bool { fold != nil }
    private var msaa: MTLTexture?

    init(kit: SplashKit, layout: SplashLayout, folds: Bool, grained: Bool = true) throws {
        self.kit = kit
        fold = folds ? kit.fold : nil
        timeline = SplashTimeline(layout: layout, theme: kit.art.theme, textured: grained && kit.grain != nil)
    }

    /// One frame: what is in the opening, then the sheet over it, then the corner while it turns.
    /// `t = .infinity` draws nothing (a clear frame); `t < 0` the still splash, and before that the fold.
    func encode(t: Double, into target: MTLTexture) -> MTLCommandBuffer? {
        guard let cb = kit.queue.makeCommandBuffer() else { return nil }
        if msaa?.width != target.width || msaa?.height != target.height {
            msaa = PaperMetal.multisampleTarget(device: kit.device, .bgra8Unorm, like: target)
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = msaa
        pass.colorAttachments[0].resolveTexture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.colorAttachments[0].storeAction = .multisampleResolve
        guard let enc = cb.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        enc.setCullMode(.none)
        let turned = t + SplashFold.added
        if let fold, t < 0, turned < SplashFold.duration {
            encodeSheet(timeline.uniforms(at: -1), mark: fold.base, into: enc)
            encodeCorner(fold, at: SplashFold.progress(at: turned), into: enc)
        } else if t.isFinite {
            encodeSheet(timeline.uniforms(at: t), mark: kit.mark, into: enc)
        }
        enc.endEncoding()
        return cb
    }

    /// The opening and the sheet, wearing `mark`.
    private func encodeSheet(_ uniforms: SplashUniforms, mark: MTLTexture, into enc: MTLRenderCommandEncoder) {
        var u = uniforms
        let size = MemoryLayout<SplashUniforms>.stride
        enc.setVertexBytes(&u, length: size, index: 0)
        enc.setFragmentBytes(&u, length: size, index: 0)
        enc.setFragmentSamplerState(kit.smooth, index: 0)
        enc.setFragmentSamplerState(kit.exact, index: 1)
        enc.setFragmentSamplerState(kit.stretch, index: 2)

        enc.setRenderPipelineState(kit.hole)
        enc.setFragmentTexture(kit.dawn, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)

        enc.setRenderPipelineState(kit.sheet)
        enc.setFragmentTexture(mark, index: 0)
        enc.setFragmentTexture(kit.field, index: 1)
        enc.setFragmentTexture(kit.grain ?? kit.field, index: 2)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    /// The corner at `progress` of its turn, over the ring that is already drawn: the paper that
    /// faces the viewer, the shadows on it and on the ring, then the paper that hangs over them.
    private func encodeCorner(_ fold: SplashFoldKit, at progress: Double, into enc: MTLRenderCommandEncoder) {
        let layout = timeline.layout, unit = Float(layout.unit)
        let shape = SplashFold.shape(progress, unit: layout.unit)
        var u = SplashFold.uniforms(at: progress, shape: shape, layout: layout, theme: timeline.theme)
        let size = MemoryLayout<SplashFoldUniforms>.stride, row = MemoryLayout<SIMD4<Float>>.stride
        enc.setVertexBytes(&u, length: size, index: 0)
        enc.setFragmentBytes(&u, length: size, index: 0)
        let strip = SplashFold.stripRows(shape, unit: unit, margin: Float(1 / layout.scale))
        func paper(_ rows: ArraySlice<SIMD4<Float>>) {
            guard rows.count > 1 else { return }
            enc.setRenderPipelineState(fold.corner)
            enc.setVertexBytes(Array(rows), length: rows.count * row, index: 1)
            enc.setFragmentTexture(fold.front, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: rows.count * 2)
        }
        paper(strip.rows[..<strip.rising])
        if u.shade.y > 0 {
            enc.setRenderPipelineState(fold.rest)
            enc.setFragmentTexture(fold.resting, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        if u.shade.x > 0 {
            let casters = SplashFold.castRows(shape, unit: unit)
            enc.setRenderPipelineState(fold.cast)
            enc.setFragmentBytes(casters, length: casters.count * row, index: 1)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        if strip.rising < strip.rows.count { paper(strip.rows[(strip.rising - 1)...]) }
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

    static func archiveURL(kind: String, shaderSource: String, device: MTLDevice, sampleCount: Int, depth: Bool = true, directory: URL) -> URL {
        var hash = SplashDiskCache.FNV64()
        hash.mix(archiveVersion)
        hash.mix(kind)
        hash.mix(shaderSource)
        hash.mix(device.name)
        hash.mix(ProcessInfo.processInfo.operatingSystemVersionString)
        hash.mix(UInt32(sampleCount))
        hash.mix(UInt64(MTLPixelFormat.bgra8Unorm.rawValue))
        hash.mix(UInt64((depth ? MTLPixelFormat.depth32Float : .invalid).rawValue))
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
