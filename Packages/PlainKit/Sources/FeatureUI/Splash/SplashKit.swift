#if canImport(Metal)
import Foundation
import Metal
import QuartzCore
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
    let grain: MTLTexture?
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
            try PaperMetal.pipeline(device: device, library: library, vertex: vertex, fragment: fragment, archive: loadedArchive)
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
            try PaperMetal.depthState(device: device, compare, write: write)
        }
        // The rolled rim lies over the sheet it came from: nearer wins.
        sheetDepth = try depthState(.less, write: true)
        // Drawn first, under everything.
        holeDepth = try depthState(.always, write: false)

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
        guard let bytes = bitmap.bytes else { throw SplashError(description: "no texture") }
        return try PaperMetal.texture(bytes: bytes, width: bitmap.width, height: bitmap.height, bytesPerRow: bitmap.bytesPerRow,
                                      device: device, queue: queue, mipmapped: mipmapped)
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
            try PaperMetal.pipeline(device: device, library: library, vertex: vertex, fragment: fragment, archive: loadedArchive)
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
            try PaperMetal.depthState(device: device, compare, write: write)
        }
        cornerDepth = try depthState(.lessEqual, write: true)
        shadowDepth = try depthState(.less, write: false)
        blur = try PaperMetal.sampler(device: device, .linear, .clampToZero, mip: .linear)
        guard let art = draw() else { throw SplashError(description: "no fold pictures") }
        base = try SplashKit.texture(art.base, device: device, queue: queue)
        contact = try SplashKit.texture(art.shadow, device: device, queue: queue)
        front = try SplashKit.texture(art.front, device: device, queue: queue, mipmapped: true)
        back = try SplashKit.texture(art.back, device: device, queue: queue)
        // Clockwise on screen while flat, so the paper side is the front face.
        let idx = PaperMetal.gridIndices(columns: Self.grid, rows: Self.grid)
        guard let buffer = device.makeBuffer(bytes: idx, length: idx.count * MemoryLayout<UInt16>.stride, options: .storageModeShared) else {
            throw SplashError(description: "no index buffer")
        }
        indices = buffer
        indexCount = idx.count
    }
}

/// Draws one frame of the splash, the fold or the dive, into a texture. The renderer calls it for each
/// frame on its own thread; tests call it off screen, on a Mac too.
///
/// Not thread-safe: one thread at a time has it, as it has the renderer.
nonisolated final class SplashPainter {
    let kit: SplashKit
    let timeline: SplashTimeline
    private let mesh: MTLBuffer
    private let fold: SplashFoldKit?
    /// It draws the fold before the dive.
    var folds: Bool { fold != nil }
    private var msaa: MTLTexture?
    private var depth: MTLTexture?

    init(kit: SplashKit, layout: SplashLayout, folds: Bool, grained: Bool = true) throws {
        let vertices = SplashMesh.vertices(window: Float(layout.holeRadius), far: Float(hypot(layout.size.width, layout.size.height)))
        guard let mesh = kit.device.makeBuffer(bytes: vertices, length: vertices.count * MemoryLayout<SIMD4<Float>>.stride,
                                               options: .storageModeShared) else {
            throw SplashError(description: "no mesh")
        }
        self.mesh = mesh
        self.kit = kit
        fold = folds ? kit.fold : nil
        timeline = SplashTimeline(layout: layout, theme: kit.art.theme, textured: grained && kit.grain != nil)
    }

    /// One frame: what is in the opening, then the sheet. `t = .infinity` draws nothing (a clear
    /// frame); `t < 0` the still splash.
    func encode(t: Double, into target: MTLTexture) -> MTLCommandBuffer? {
        guard let cb = kit.queue.makeCommandBuffer() else { return nil }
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
            enc.setFragmentTexture(kit.grain ?? kit.field, index: 2)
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
        enc.setFragmentTexture(kit.grain ?? kit.field, index: 2)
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
        PaperMetal.multisampleTarget(device: kit.device, format, like: like)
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
