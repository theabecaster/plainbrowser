// Still frames of the notice sticker, drawn by the app's own shader without a simulator.
// swiftc PaperMetal.swift NoticeStickerShader.swift NoticeStickerMotion.swift main.swift -o draw && ./draw <out folder>
// Stills, strips of frames, and a film at 120 frames a second.
import AVFoundation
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

func pipeline(_ v: String, _ f: String) throws -> MTLRenderPipelineState {
    let d = MTLRenderPipelineDescriptor()
    d.vertexFunction = library.makeFunction(name: v)
    d.fragmentFunction = library.makeFunction(name: f)
    d.rasterSampleCount = 4
    d.depthAttachmentPixelFormat = .depth32Float
    let c = d.colorAttachments[0]!
    c.pixelFormat = .bgra8Unorm
    c.isBlendingEnabled = true
    c.sourceRGBBlendFactor = .one; c.sourceAlphaBlendFactor = .one
    c.destinationRGBBlendFactor = .oneMinusSourceAlpha; c.destinationAlphaBlendFactor = .oneMinusSourceAlpha
    return try device.makeRenderPipelineState(descriptor: d)
}

let shadePipe = try pipeline("shade_vertex", "shade_fragment"), sheetPipe = try pipeline("sheet_vertex", "sheet_fragment")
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

let w = Int(area.width * scale), h = Int(area.height * scale)
let color = target(.bgra8Unorm, w, h), ms = target(.bgra8Unorm, w, h, samples: 4), depth = target(.depth32Float, w, h, samples: 4)
let pages = [false: page(dark: false), true: page(dark: true)]
var gpu: [Double] = []

/// One frame over the page, into `pixels` (BGRA, `row` bytes a row).
func render(_ uniforms: NoticeStickerUniforms?, dark: Bool, into pixels: UnsafeMutablePointer<UInt8>, row: Int) {
    let back = pages[dark]!
    for y in 0..<h { memcpy(pixels + y * row, back.data! + y * back.bytesPerRow, w * 4) }
    guard var u = uniforms else { return }
    let size = MemoryLayout<NoticeStickerUniforms>.stride
    let cb = queue.makeCommandBuffer()!
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = ms; pass.colorAttachments[0].resolveTexture = color
    pass.colorAttachments[0].loadAction = .clear; pass.colorAttachments[0].storeAction = .multisampleResolve
    pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
    pass.depthAttachment.texture = depth; pass.depthAttachment.loadAction = .clear; pass.depthAttachment.storeAction = .dontCare
    let enc = cb.makeRenderCommandEncoder(descriptor: pass)!
    enc.setVertexBytes(&u, length: size, index: 0); enc.setFragmentBytes(&u, length: size, index: 0)
    enc.setFragmentSamplerState(clamp, index: 0); enc.setFragmentSamplerState(tiled, index: 1)
    enc.setFragmentTexture(front, index: 0); enc.setFragmentTexture(fibers, index: 1)
    enc.setFrontFacing(.clockwise)
    for (pipe, state) in [(shadePipe, depthOff), (sheetPipe, depthOn)] {
        enc.setRenderPipelineState(pipe); enc.setDepthStencilState(state)
        enc.drawIndexedPrimitives(type: .triangle, indexCount: indices.count, indexType: .uint16, indexBuffer: indexBuffer, indexBufferOffset: 0)
    }
    enc.endEncoding()
    cb.commit(); cb.waitUntilCompleted()
    if let e = cb.error { print("GPU error", e) }
    gpu.append((cb.gpuEndTime - cb.gpuStartTime) * 1000)
    var top = [UInt8](repeating: 0, count: w * h * 4)
    color.getBytes(&top, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
    top.withUnsafeBufferPointer { top in
        for y in 0..<h { for x in 0..<w {
            let i = (y * w + x) * 4, j = y * row + x * 4, a = Int(top[i + 3])
            if a == 0 { continue }
            for k in 0..<3 { pixels[j + k] = UInt8(min(255, Int(top[i + k]) + Int(pixels[j + k]) * (255 - a) / 255)) }
        } }
    }
}

func still(_ name: String, _ u: NoticeStickerUniforms, dark: Bool) throws {
    let c = page(dark: dark), b = c.data!.assumingMemoryBound(to: UInt8.self)
    render(u, dark: dark, into: b, row: c.bytesPerRow)
    func linear(_ v: UInt8) -> Double { let c = Double(v) / 255; return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
    var l: [Double] = []
    // The words against their paper: the 2nd and 98th percentile of light round the name and line.
    for y in Int(78 * scale)..<Int(120 * scale) { for x in Int(66 * scale)..<Int(245 * scale) {
        let j = y * c.bytesPerRow + x * 4
        l.append(0.0722 * linear(b[j]) + 0.7152 * linear(b[j + 1]) + 0.2126 * linear(b[j + 2]))
    } }
    l.sort()
    print(name, dark ? "dark" : "light", String(format: "contrast %.1f : 1", (l[l.count * 98 / 100] + 0.05) / (l[l.count * 2 / 100] + 0.05)))
    let png = NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!
    try png.write(to: out.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
}

func motion(_ seed: UInt64, dark: Bool) -> NoticeStickerMotion {
    NoticeStickerMotion(
        area: SIMD2(Float(area.width), Float(area.height)), sheet: SIMD2(Float(card.width), Float(card.height)), radius: Float(radius),
        middle: SIMD2(Float(cardMiddle.x - area.width / 2), Float(cardMiddle.y - area.height / 2)), isDark: dark, seed: seed
    )
}

/// The film: one left alone, one thrown up, one thrown aside, and two more left alone.
let stay = 4.0
func shot(at t: Double, dark: Bool) -> NoticeStickerUniforms? {
    var t = t - 0.4
    for (n, seed) in [UInt64(11), 24, 35, 46, 57].enumerated() {
        guard t >= 0 else { return nil }
        let m = motion(seed, dark: dark)
        if t < NoticeStickerMotion.pressed { return m.uniforms(.press(t), age: 0) }
        let up = SIMD2<Float>(0, -1), aside = SIMD2<Float>(1, 0)
        if n == 1 || n == 2 {
            let way = n == 1 ? up : aside, start = 1.6, drag = 0.35, far: Float = n == 1 ? 58 : 150, age = m.age(at: min(t, start), of: stay)
            if t < start { return m.uniforms(.rest, age: age) }
            if t < start + drag {
                let k = Float((t - start) / drag)
                return m.uniforms(.peel(way), age: age, travel: far * k * k * (3 - 2 * k))
            }
            let gone = t - start - drag
            if gone < NoticeStickerMotion.thrownTime { return m.uniforms(.thrown(way, speed: 900, gone), age: age, travel: far) }
            t = gone - NoticeStickerMotion.thrownTime - 0.4
            continue
        }
        if t < stay { return m.uniforms(.rest, age: m.age(at: t, of: stay)) }
        if t < stay + NoticeStickerMotion.fallTime { return m.uniforms(.fall(t - stay), age: m.age(at: stay, of: stay)) }
        t -= stay + NoticeStickerMotion.fallTime + 0.4
    }
    return nil
}

func film(dark: Bool) async throws {
    let url = out.appendingPathComponent("sticker-\(dark ? "dark" : "light").mp4")
    let writer = try AVAssetWriter(url: url, fileType: .mp4)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: w, AVVideoHeightKey: h,
        AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 24_000_000],
    ])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
    ])
    writer.add(input)
    writer.startWriting()
    writer.startSession(atSourceTime: .zero)
    for n in 0..<Int(22.5 * 120) {
        while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
        CVPixelBufferLockBaseAddress(buffer!, [])
        render(shot(at: Double(n) / 120, dark: dark), dark: dark, into: CVPixelBufferGetBaseAddress(buffer!)!.assumingMemoryBound(to: UInt8.self),
               row: CVPixelBufferGetBytesPerRow(buffer!))
        CVPixelBufferUnlockBaseAddress(buffer!, [])
        adaptor.append(buffer!, withPresentationTime: CMTime(value: CMTimeValue(n), timescale: 120))
    }
    input.markAsFinished()
    await writer.finishWriting()
    if let e = writer.error { print("film", e) }
}

/// Frames of a motion one under the other, `step` seconds apart.
func strip(_ name: String, _ count: Int, _ frame: (Int) -> NoticeStickerUniforms) throws {
    for n in 0..<count { try still(String(format: "strip-%@-%02d", name, n), frame(n), dark: false) }
}

try? FileManager.default.removeItem(at: out)
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
for dark in [false, true] {
    let m = motion(11, dark: dark)
    try still("1-fresh", m.uniforms(.rest, age: 0), dark: dark)
    try still("2-oldest", m.uniforms(.rest, age: NoticeStickerMotion.oldest), dark: dark)
    try still("3-peeled", m.uniforms(.peel(SIMD2(0, -1)), age: 0.3, travel: 40), dark: dark)
    try still("4-fall", m.uniforms(.fall(0.30), age: NoticeStickerMotion.oldest), dark: dark)
}
let m = motion(11, dark: false)
try strip("press", 8) { m.uniforms(.press(Double($0) * 0.04), age: 0) }
try strip("fall", 8) { m.uniforms(.fall(0.04 + Double($0) * 0.06), age: NoticeStickerMotion.oldest) }
try strip("up", 8) { m.uniforms(.peel(SIMD2(0, -1)), age: 0.3, travel: 4 + Float($0) * 12) }
try strip("aside", 8) { m.uniforms(.peel(SIMD2(1, 0)), age: 0.3, travel: 10 + Float($0) * 45) }
gpu.removeAll()
try await film(dark: false)
try await film(dark: true)
gpu.sort()
print(String(format: "gpu ms a frame: middle %.2f, worst of a hundred %.2f", gpu[gpu.count / 2], gpu[gpu.count * 99 / 100]))
