// Still frames of the notice sticker, drawn by the app's own shader without a simulator.
// swiftc PaperMetal.swift NoticeStickerShader.swift main.swift -o stills && ./stills <out folder>
import AppKit
import Metal
import simd

let out = URL(fileURLWithPath: CommandLine.arguments[1])
let device = MTLCreateSystemDefaultDevice()!, queue = device.makeCommandQueue()!
let library = try device.makeLibrary(source: noticeStickerShaderSource, options: nil)
let scale: CGFloat = 3
let area = CGSize(width: 402, height: 250), card = CGSize(width: 386, height: 65), radius: CGFloat = 22, border: CGFloat = 2.5
let cardMiddle = CGPoint(x: 201, y: 66 + 32.5)

func color(_ hex: Int, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: a)
}

func draw(_ size: CGSize, _ body: () -> Void) -> CGContext {
    let c = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8, bytesPerRow: 0,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
    c.translateBy(x: 0, y: CGFloat(c.height))
    c.scaleBy(x: scale, y: -scale)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: true)
    body()
    NSGraphicsContext.restoreGraphicsState()
    return c
}

func texture(_ c: CGContext) -> MTLTexture {
    let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: c.width, height: c.height, mipmapped: false)
    d.usage = .shaderRead
    let t = device.makeTexture(descriptor: d)!
    t.replace(region: MTLRegionMake2D(0, 0, c.width, c.height), mipmapLevel: 0, withBytes: c.data!, bytesPerRow: c.bytesPerRow)
    return t
}

func serif(_ size: CGFloat) -> NSFont {
    NSFont(descriptor: NSFont.systemFont(ofSize: size, weight: .semibold).fontDescriptor.withDesign(.serif)!, size: size)!
}

let ink = color(0x0A2133)
/// The card's own picture: alpha 1 where the paper is bare, 0 under ink, colors opaque.
func picture() -> MTLTexture {
    func words(_ tint: NSColor) {
        ("Ana Reyes" as NSString).draw(at: CGPoint(x: 56, y: 11), withAttributes: [.font: serif(17), .foregroundColor: tint])
        ("Are you at the station yet?" as NSString).draw(at: CGPoint(x: 56, y: 33), withAttributes: [.font: NSFont.systemFont(ofSize: 15), .foregroundColor: tint])
    }
    let c = draw(card) {
        NSColor.white.setFill()
        CGRect(origin: .zero, size: card).fill()
        color(0xFFF6E6).setFill()
        NSBezierPath(roundedRect: CGRect(origin: .zero, size: card).insetBy(dx: border, dy: border), xRadius: radius - border, yRadius: radius - border).fill()
        color(0xBFF0E4).setFill()
        NSBezierPath(ovalIn: CGRect(x: 16, y: 16.5, width: 32, height: 32)).fill()
        ("A" as NSString).draw(at: CGPoint(x: 26.6, y: 23), withAttributes: [.font: serif(14), .foregroundColor: ink])
        words(ink)
    }
    let mask = draw(card) {
        NSColor.black.setFill()
        words(.black)
        NSBezierPath(ovalIn: CGRect(x: 16, y: 16.5, width: 32, height: 32)).fill()
    }
    let p = c.data!.assumingMemoryBound(to: UInt8.self), m = mask.data!.assumingMemoryBound(to: UInt8.self)
    for y in 0..<c.height { for x in 0..<c.width { p[y * c.bytesPerRow + x * 4 + 3] = 255 - m[y * mask.bytesPerRow + x * 4 + 3] } }
    return texture(c)
}

/// r, g: fibers and specks; b, a: the slope of the surface. Tiles.
func grain() -> MTLTexture {
    let n = 384
    var rng = SystemRandomNumberGeneratorSeeded(seed: 7)
    var h = [Float](repeating: 0, count: n * n)
    for cell in [2, 3, 6, 12, 48, 96] {
        let m = n / cell
        let v = (0..<m * m).map { _ in Float.random(in: -1...1, using: &rng) }
        let weight: Float = [2: 0.45, 3: 0.35, 6: 0.25, 12: 0.2, 48: 0.35, 96: 0.5][cell]!
        for y in 0..<n { for x in 0..<n {
            let fx = Float(x) / Float(cell), fy = Float(y) / Float(cell)
            let ix = Int(fx), iy = Int(fy)
            var tx = fx - Float(ix), ty = fy - Float(iy)
            tx = tx * tx * (3 - 2 * tx); ty = ty * ty * (3 - 2 * ty)
            func at(_ a: Int, _ b: Int) -> Float { v[(b % m) * m + a % m] }
            let top = at(ix, iy) * (1 - tx) + at(ix + 1, iy) * tx, low = at(ix, iy + 1) * (1 - tx) + at(ix + 1, iy + 1) * tx
            h[y * n + x] += weight * (top * (1 - ty) + low * ty)
        } }
    }
    // Fibers: short, thin, every way.
    for _ in 0..<900 {
        var x = Float.random(in: 0..<Float(n), using: &rng), y = Float.random(in: 0..<Float(n), using: &rng)
        var a = Float.random(in: 0..<(2 * .pi), using: &rng)
        let bright = Float.random(in: -0.5...0.5, using: &rng)
        for _ in 0..<Int.random(in: 8...26, using: &rng) {
            h[(Int(y) % n) * n + Int(x) % n] += bright
            a += Float.random(in: -0.25...0.25, using: &rng)
            x = (x + cos(a) + Float(n)).truncatingRemainder(dividingBy: Float(n))
            y = (y + sin(a) + Float(n)).truncatingRemainder(dividingBy: Float(n))
        }
    }
    var px = [UInt8](repeating: 0, count: n * n * 4)
    func byte(_ v: Float) -> UInt8 { UInt8(max(0, min(255, 127.5 + v * 127.5))) }
    for y in 0..<n { for x in 0..<n {
        let i = y * n + x, r = y * n + (x + 1) % n, d = ((y + 1) % n) * n + x
        px[i * 4] = byte(h[i] * 0.7)
        px[i * 4 + 1] = byte(h[((y + 131) % n) * n + (x + 57) % n] * 0.7)
        px[i * 4 + 2] = byte(h[r] - h[i])
        px[i * 4 + 3] = byte(h[d] - h[i])
    } }
    let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: n, height: n, mipmapped: true)
    let t = device.makeTexture(descriptor: d)!
    t.replace(region: MTLRegionMake2D(0, 0, n, n), mipmapLevel: 0, withBytes: px, bytesPerRow: n * 4)
    let cb = queue.makeCommandBuffer()!, b = cb.makeBlitCommandEncoder()!
    b.generateMipmaps(for: t); b.endEncoding(); cb.commit(); cb.waitUntilCompleted()
    return t
}

struct SystemRandomNumberGeneratorSeeded: RandomNumberGenerator {
    var seed: UInt64
    mutating func next() -> UInt64 {
        seed &+= 0x9E37_79B9_7F4A_7C15
        var z = seed
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

func pipeline(_ v: String, _ f: String, _ format: MTLPixelFormat, samples: Int, max: Bool = false) throws -> MTLRenderPipelineState {
    let d = MTLRenderPipelineDescriptor()
    d.vertexFunction = library.makeFunction(name: v)
    d.fragmentFunction = library.makeFunction(name: f)
    d.rasterSampleCount = samples
    let c = d.colorAttachments[0]!
    c.pixelFormat = format
    c.isBlendingEnabled = true
    if max { c.rgbBlendOperation = .max; c.alphaBlendOperation = .max }
    c.sourceRGBBlendFactor = .one; c.sourceAlphaBlendFactor = .one
    c.destinationRGBBlendFactor = max ? .one : .oneMinusSourceAlpha
    c.destinationAlphaBlendFactor = max ? .one : .oneMinusSourceAlpha
    if !max { d.depthAttachmentPixelFormat = .depth32Float }
    return try device.makeRenderPipelineState(descriptor: d)
}

let dropPipe = try pipeline("drop_vertex", "drop_fragment", .rgba16Float, samples: 1, max: true)
let pagePipe = try pipeline("page_vertex", "page_fragment", .bgra8Unorm, samples: 4)
let sheetPipe = try pipeline("sheet_vertex", "sheet_fragment", .bgra8Unorm, samples: 4)
var indices: [UInt16] = []
for row in 0..<(NoticeStickerMesh.rows - 1) { for col in 0..<(NoticeStickerMesh.columns - 1) {
    let i = UInt16(row * NoticeStickerMesh.columns + col), r = i + 1, d = i + UInt16(NoticeStickerMesh.columns)
    indices += [i, r, d, r, d + 1, d]
} }
let indexBuffer = device.makeBuffer(bytes: indices, length: indices.count * 2)!
func sampler(_ mode: MTLSamplerAddressMode) -> MTLSamplerState {
    let d = MTLSamplerDescriptor()
    d.minFilter = .linear; d.magFilter = .linear; d.mipFilter = .linear
    d.sAddressMode = mode; d.tAddressMode = mode
    return device.makeSamplerState(descriptor: d)!
}
let clamp = sampler(.clampToEdge), tiled = sampler(.repeat)
let depthOn: MTLDepthStencilState = { let d = MTLDepthStencilDescriptor(); d.depthCompareFunction = .lessEqual; d.isDepthWriteEnabled = true; return device.makeDepthStencilState(descriptor: d)! }()
let depthOff: MTLDepthStencilState = { let d = MTLDepthStencilDescriptor(); d.depthCompareFunction = .always; return device.makeDepthStencilState(descriptor: d)! }()
let front = picture(), fibers = grain()

func target(_ f: MTLPixelFormat, _ w: Int, _ h: Int, samples: Int = 1, mips: Bool = false) -> MTLTexture {
    let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: f, width: w, height: h, mipmapped: mips)
    d.usage = [.renderTarget, .shaderRead]
    if samples > 1 { d.textureType = .type2DMultisample; d.sampleCount = samples; d.usage = .renderTarget; d.storageMode = .private }
    return device.makeTexture(descriptor: d)!
}

func page(dark: Bool) -> CGContext {
    draw(area) {
        (dark ? color(0x121212) : .white).setFill()
        CGRect(origin: .zero, size: area).fill()
        let text = dark ? color(0xE8E8E8) : .black
        ("3:14" as NSString).draw(at: CGPoint(x: 56, y: 22), withAttributes: [.font: NSFont.systemFont(ofSize: 17, weight: .semibold), .foregroundColor: text])
        ("The Quiet Page" as NSString).draw(at: CGPoint(x: 20, y: 140), withAttributes: [.font: NSFont.systemFont(ofSize: 34, weight: .bold), .foregroundColor: text])
        ("By Plain Tester" as NSString).draw(at: CGPoint(x: 20, y: 210), withAttributes: [.font: NSFont.systemFont(ofSize: 17), .foregroundColor: text])
    }
}

func turn(x: Float, y: Float, z: Float, at: SIMD3<Float>) -> (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) {
    let q = simd_quatf(angle: z, axis: [0, 0, 1]) * simd_quatf(angle: y, axis: [0, 1, 0]) * simd_quatf(angle: x, axis: [1, 0, 0])
    let m = simd_float3x3(q)
    func row(_ i: Int) -> SIMD4<Float> { SIMD4(m[0][i], m[1][i], m[2][i], at[i]) }
    return (row(0), row(1), row(2))
}

func render(_ name: String, dark: Bool, _ change: (inout NoticeStickerUniforms) -> Void) throws {
    let w = Int(area.width * scale), h = Int(area.height * scale)
    let mid = SIMD3<Float>(Float(cardMiddle.x - area.width / 2), Float(cardMiddle.y - area.height / 2), 0)
    let level = turn(x: 0, y: 0, z: -0.008, at: mid)
    var u = NoticeStickerUniforms(
        view: SIMD4(Float(area.width), Float(area.height), 900, dark ? 0 : 1),
        sheet: SIMD4(Float(card.width), Float(card.height), Float(radius), Float(border)),
        curl: SIMD4(0.7, -0.7, 1000, 0), curl2: SIMD4(0, 0.25, 0, 1), bend: SIMD4(1, 0, 0, 0), crease: SIMD4(0, 0, 1, 0),
        row0: level.0, row1: level.1, row2: level.2, light: SIMD4(-0.1, -0.12, dark ? 1.6 : 1, 1)
    )
    change(&u)
    let color = target(.bgra8Unorm, w, h), ms = target(.bgra8Unorm, w, h, samples: 4), depth = target(.depth32Float, w, h, samples: 4)
    let drop = target(.rgba16Float, w / 2, h / 2, mips: true)
    let back = page(dark: dark)
    color.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: back.data!, bytesPerRow: back.bytesPerRow)
    let size = MemoryLayout<NoticeStickerUniforms>.stride
    let cb = queue.makeCommandBuffer()!
    let p0 = MTLRenderPassDescriptor()
    p0.colorAttachments[0].texture = drop; p0.colorAttachments[0].loadAction = .clear; p0.colorAttachments[0].storeAction = .store
    p0.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
    var enc = cb.makeRenderCommandEncoder(descriptor: p0)!
    enc.setRenderPipelineState(dropPipe)
    enc.setVertexBytes(&u, length: size, index: 0); enc.setFragmentBytes(&u, length: size, index: 0)
    enc.drawIndexedPrimitives(type: .triangle, indexCount: indices.count, indexType: .uint16, indexBuffer: indexBuffer, indexBufferOffset: 0)
    enc.endEncoding()
    let blit = cb.makeBlitCommandEncoder()!
    blit.generateMipmaps(for: drop); blit.endEncoding()
    // Over nothing, as in the app's transparent layer; laid on the page below.
    let over = target(.bgra8Unorm, w, h)
    let p1 = MTLRenderPassDescriptor()
    p1.colorAttachments[0].texture = ms; p1.colorAttachments[0].resolveTexture = over
    p1.colorAttachments[0].loadAction = .clear; p1.colorAttachments[0].storeAction = .multisampleResolve
    p1.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
    p1.depthAttachment.texture = depth; p1.depthAttachment.loadAction = .clear; p1.depthAttachment.storeAction = .dontCare
    enc = cb.makeRenderCommandEncoder(descriptor: p1)!
    enc.setVertexBytes(&u, length: size, index: 0); enc.setFragmentBytes(&u, length: size, index: 0)
    enc.setFragmentSamplerState(clamp, index: 0); enc.setFragmentSamplerState(tiled, index: 1)
    enc.setRenderPipelineState(pagePipe); enc.setDepthStencilState(depthOff)
    enc.setFragmentTexture(drop, index: 0)
    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    enc.setRenderPipelineState(sheetPipe); enc.setDepthStencilState(depthOn)
    enc.setFrontFacing(.clockwise)
    enc.setFragmentTexture(front, index: 0); enc.setFragmentTexture(fibers, index: 1); enc.setFragmentTexture(drop, index: 2)
    for part: UInt32 in [0, 1] {
        var lifted = part
        enc.setFragmentBytes(&lifted, length: 4, index: 1)
        enc.drawIndexedPrimitives(type: .triangle, indexCount: indices.count, indexType: .uint16, indexBuffer: indexBuffer, indexBufferOffset: 0)
    }
    enc.endEncoding()
    cb.commit(); cb.waitUntilCompleted()
    if let e = cb.error { print("GPU error", e) }
    var top = [UInt8](repeating: 0, count: w * h * 4)
    over.getBytes(&top, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
    let b = back.data!.assumingMemoryBound(to: UInt8.self)
    for y in 0..<h { for x in 0..<w {
        let i = (y * w + x) * 4, j = y * back.bytesPerRow + x * 4, a = Int(top[i + 3])
        for k in 0..<3 { b[j + k] = UInt8(min(255, Int(top[i + k]) + Int(b[j + k]) * (255 - a) / 255)) }
        b[j + 3] = 255
    } }
    // The words against their paper: the 2nd and 98th percentile of light round the name and line.
    if !name.hasPrefix("4") {
        func linear(_ v: UInt8) -> Double { let c = Double(v) / 255; return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        var l: [Double] = []
        for y in Int(78 * scale)..<Int(120 * scale) { for x in Int(66 * scale)..<Int(245 * scale) {
            let j = y * back.bytesPerRow + x * 4
            l.append(0.0722 * linear(b[j]) + 0.7152 * linear(b[j + 1]) + 0.2126 * linear(b[j + 2]))
        } }
        l.sort()
        print(String(format: "  contrast %.1f : 1", (l[l.count * 98 / 100] + 0.05) / (l[l.count * 2 / 100] + 0.05)))
    }
    let rep = NSBitmapImageRep(cgImage: back.makeImage()!)
    try rep.representation(using: .png, properties: [:])!.write(to: out.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
    print(name, dark ? "dark" : "light", String(format: "gpu %.2f ms", (cb.gpuEndTime - cb.gpuStartTime) * 1000))
}

/// The top right corner's lift, `depth` points in from the tip of the rounded corner.
func lift(_ u: inout NoticeStickerUniforms, depth: Float, angle: Float, tightness: Float, slant: Float = -0.62) {
    let d = SIMD2<Float>(cos(slant), sin(slant))
    let r = Float(radius), corner = SIMD2(Float(card.width) / 2 - r, -Float(card.height) / 2 + r)
    u.curl = SIMD4(d.x, d.y, simd_dot(corner, d) + r - depth, tightness)
    u.curl2.x = angle
}

try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
let mid = SIMD3<Float>(Float(cardMiddle.x - area.width / 2), Float(cardMiddle.y - area.height / 2), 0)
for dark in [false, true] {
    try render("1-fresh", dark: dark) { _ in }
    try render("2-half", dark: dark) { u in
        u.curl2.z = 0.5
        lift(&u, depth: 17, angle: 0.75, tightness: 0.07)
        u.bend.w = 0.35
        u.crease = SIMD4(168, -14, 128, 24)
    }
    try render("3-lifted", dark: dark) { u in
        u.curl2.z = 1
        lift(&u, depth: 30, angle: 2.5, tightness: 0.135)
        u.bend.w = 0.8
        u.crease = SIMD4(164, -10, 122, 27)
    }
    try render("4-fall", dark: dark) { u in
        u.curl2.z = 1
        lift(&u, depth: 34, angle: 1.7, tightness: 0.07)
        u.bend = SIMD4(cos(-0.5), sin(-0.5), 0.0032, 0.8)
        u.crease = SIMD4(164, -10, 122, 27)
        (u.row0, u.row1, u.row2) = turn(x: -0.5, y: 0.1, z: 0.13, at: mid + SIMD3(4, 44, 20))
    }
}
