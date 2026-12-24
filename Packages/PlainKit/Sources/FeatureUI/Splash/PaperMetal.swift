/// What the splash's renderer and the Passport card's turn share (below). The light is plain text,
/// so the splash's shader source, which uses it, is the same on every platform.
nonisolated enum PaperMetal {
    /// The dive's light on paper whose unit normal is `n`: top left, in front; ambient and diffuse
    /// normalized so flat paper facing the viewer gets exactly 1, so a still frame is its picture.
    /// Declares `L`, `ka`, `kd` and `lit`. Interpolated into the dive's shader where the dive had
    /// these four lines, byte for byte.
    static let lightSource = """
        float3 L = normalize(float3(-0.35, -0.55, 0.75));     // top left, in front
        const float ka = 0.55, kd = 0.45;
        // Normalized so the flat sheet gets exactly 1.
        float lit = (ka + kd * max(dot(n, L), 0.0)) / (ka + kd * L.z);
    """
}

#if canImport(UIKit)
import Metal
import QuartzCore

/// What the splash's renderer and the Passport card's turn (`PaperCardKit`) share: paper lit by the
/// one light, pipelines set up one way, pictures uploaded one way, multisampled targets that never
/// leave the GPU's tile memory, and the `vertex_id`-indexed grid the fold's corner is drawn on.
/// Built here once so the two cannot drift apart; the splash's shaders and calls are unchanged by it
/// (`PaperMetalTests.theSplashShadersAreUnchanged` pins their sources).
nonisolated extension PaperMetal {

    /// A render pipeline as the splash makes them: 4x MSAA, depth, premultiplied blending into
    /// `bgra8Unorm` (gamma space, as Core Animation composes), from the archive when it has it.
    static func pipeline(
        device: MTLDevice, library: MTLLibrary, vertex: String, fragment: String, archive: (any MTLBinaryArchive)?,
        blend: MTLBlendOperation = .add, samples: Int = SplashKit.sampleCount
    ) throws -> (MTLRenderPipelineState, MTLRenderPipelineDescriptor, Bool) {
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: vertex)
        d.fragmentFunction = library.makeFunction(name: fragment)
        d.rasterSampleCount = samples
        d.depthAttachmentPixelFormat = .depth32Float
        let c = d.colorAttachments[0]!
        c.pixelFormat = .bgra8Unorm
        c.isBlendingEnabled = true
        c.rgbBlendOperation = blend
        c.alphaBlendOperation = blend
        c.sourceRGBBlendFactor = .one
        c.sourceAlphaBlendFactor = .one
        c.destinationRGBBlendFactor = .oneMinusSourceAlpha
        c.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        let (state, hit) = try SplashPipelineCache.makePipeline(device: device, descriptor: d, archive: archive)
        return (state, d, hit)
    }

    static func depthState(device: MTLDevice, _ compare: MTLCompareFunction, write: Bool) throws -> MTLDepthStencilState {
        let d = MTLDepthStencilDescriptor()
        d.depthCompareFunction = compare
        d.isDepthWriteEnabled = write
        guard let s = device.makeDepthStencilState(descriptor: d) else { throw SplashError(description: "no depth state") }
        return s
    }

    static func sampler(device: MTLDevice, _ filter: MTLSamplerMinMagFilter, _ address: MTLSamplerAddressMode,
                        mip: MTLSamplerMipFilter = .notMipmapped) throws -> MTLSamplerState {
        let d = MTLSamplerDescriptor()
        d.minFilter = filter
        d.magFilter = filter
        d.mipFilter = mip
        d.sAddressMode = address
        d.tAddressMode = address
        guard let s = device.makeSamplerState(descriptor: d) else { throw SplashError(description: "no sampler") }
        return s
    }

    /// A picture as a texture the shaders only read. `mipmapped`: its smaller levels made on the GPU
    /// (shadows blur by reading them).
    static func texture(
        bytes: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int, format: MTLPixelFormat = .bgra8Unorm,
        device: MTLDevice, queue: MTLCommandQueue, mipmapped: Bool = false
    ) throws -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: mipmapped)
        d.usage = .shaderRead
        d.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: d) else { throw SplashError(description: "no texture") }
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: bytes, bytesPerRow: bytesPerRow)
        if mipmapped, let cb = queue.makeCommandBuffer(), let blit = cb.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: texture)
            blit.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
        }
        return texture
    }

    /// Multisampled color or depth the size of `like`, never stored: tile memory only on Apple GPUs.
    static func multisampleTarget(device: MTLDevice, _ format: MTLPixelFormat, like: MTLTexture, samples: Int = SplashKit.sampleCount) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: like.width, height: like.height, mipmapped: false)
        if samples > 1 {
            d.textureType = .type2DMultisample
            d.sampleCount = samples
        }
        d.usage = .renderTarget
        #if targetEnvironment(simulator)
        d.storageMode = .private
        #else
        d.storageMode = .memoryless
        #endif
        return device.makeTexture(descriptor: d)
    }

    /// Triangles over a `columns` x `rows` grid of vertices numbered row by row, clockwise on screen
    /// while flat (y down), so the printed side is the front face. The fold's corner is the square
    /// case.
    static func gridIndices(columns: Int, rows: Int) -> [UInt16] {
        var idx: [UInt16] = []
        idx.reserveCapacity((columns - 1) * (rows - 1) * 6)
        for row in 0..<(rows - 1) {
            for col in 0..<(columns - 1) {
                let i = UInt16(row * columns + col), right = i + 1, down = i + UInt16(columns)
                idx += [i, right, down, right, down + 1, down]
            }
        }
        return idx
    }
}
#endif
