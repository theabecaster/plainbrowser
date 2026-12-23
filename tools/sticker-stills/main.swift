// Still frames of the notice sticker, drawn by the app's own shader without a simulator.
// swiftc PaperMetal.swift NoticeStickerShader.swift NoticeStickerMotion.swift NoticeStickerGrain.swift main.swift -o draw && ./draw <out folder>
// Stills, strips of frames, and a film at 120 frames a second.
import AVFoundation
import AppKit
import Metal
import simd

let out = URL(fileURLWithPath: CommandLine.arguments[1])
let device = MTLCreateSystemDefaultDevice()!, queue = device.makeCommandQueue()!
let library = try device.makeLibrary(source: noticeStickerShaderSource, options: nil)
let scale: CGFloat = 3
let area = CGSize(width: 402, height: 340), card = CGSize(width: 386, height: 65), radius: CGFloat = 22, border: CGFloat = 4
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

func grain() -> MTLTexture {
    let n = NoticeStickerGrain.side
    let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: n, height: n, mipmapped: true)
    let t = device.makeTexture(descriptor: d)!
    t.replace(region: MTLRegionMake2D(0, 0, n, n), mipmapLevel: 0, withBytes: NoticeStickerGrain.pixels(), bytesPerRow: n * 4)
    let cb = queue.makeCommandBuffer()!, b = cb.makeBlitCommandEncoder()!
    b.generateMipmaps(for: t); b.endEncoding(); cb.commit(); cb.waitUntilCompleted()
    return t
}

func pipeline(_ v: String, _ f: String, _ blend: MTLBlendOperation = .add) throws -> MTLRenderPipelineState {
    let d = MTLRenderPipelineDescriptor()
    d.vertexFunction = library.makeFunction(name: v)
    d.fragmentFunction = library.makeFunction(name: f)
    d.rasterSampleCount = 4
    d.depthAttachmentPixelFormat = .depth32Float
    let c = d.colorAttachments[0]!
    c.pixelFormat = .bgra8Unorm
    c.isBlendingEnabled = true
    c.rgbBlendOperation = blend; c.alphaBlendOperation = blend
    c.sourceRGBBlendFactor = .one; c.sourceAlphaBlendFactor = .one
    c.destinationRGBBlendFactor = .oneMinusSourceAlpha; c.destinationAlphaBlendFactor = .oneMinusSourceAlpha
    return try device.makeRenderPipelineState(descriptor: d)
}

let shadePipe = try pipeline("shade_vertex", "shade_fragment", .max), sheetPipe = try pipeline("sheet_vertex", "sheet_fragment")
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

let screen = CGSize(width: 402, height: 874)
func page(dark: Bool, label: String = "") -> CGContext {
    draw(screen) {
        (dark ? color(0x121212) : .white).setFill()
        CGRect(origin: .zero, size: screen).fill()
        let text = dark ? color(0xE8E8E8) : .black
        ("3:14" as NSString).draw(at: CGPoint(x: 56, y: 22), withAttributes: [.font: NSFont.systemFont(ofSize: 17, weight: .semibold), .foregroundColor: text])
        ("The Quiet Page" as NSString).draw(at: CGPoint(x: 20, y: 140), withAttributes: [.font: NSFont.systemFont(ofSize: 34, weight: .bold), .foregroundColor: text])
        ("By Plain Tester" as NSString).draw(at: CGPoint(x: 20, y: 200), withAttributes: [.font: NSFont.systemFont(ofSize: 17), .foregroundColor: text])
        let words = Array(repeating: "Reading on a phone should feel calm: the text sets the pace, the margins give it room, and nothing moves unless you ask it to.", count: 3).joined(separator: "\n\n")
        (words as NSString).draw(in: CGRect(x: 20, y: 240, width: 362, height: 480), withAttributes: [.font: NSFont.systemFont(ofSize: 19), .foregroundColor: text])
        (label as NSString).draw(at: CGPoint(x: 20, y: 800), withAttributes: [.font: NSFont.systemFont(ofSize: 22, weight: .bold), .foregroundColor: color(0xE0483A)])
    }
}

let w = Int(area.width * scale), h = Int(area.height * scale)
let color = target(.bgra8Unorm, w, h), ms = target(.bgra8Unorm, w, h, samples: 4), depth = target(.depth32Float, w, h, samples: 4)
let full = Int(screen.height * scale)
var gpu: [Double] = []

/// One frame over the page, into `pixels` (BGRA, `row` bytes a row).
func render(_ uniforms: NoticeStickerUniforms?, over back: CGContext, down: Float = 0, into pixels: UnsafeMutablePointer<UInt8>, row: Int) {
    for y in 0..<full { memcpy(pixels + y * row, back.data! + y * back.bytesPerRow, w * 4) }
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
    enc.setFragmentTexture(front, index: 0); enc.setFragmentTexture(fibers, index: 1); enc.setFragmentTexture(front, index: 2)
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
        let shift = Int(down * Float(scale))
        for y in 0..<min(h, max(full - shift, 0)) { for x in 0..<w {
            let i = (y * w + x) * 4, j = (y + shift) * row + x * 4, a = Int(top[i + 3])
            if a == 0 { continue }
            for k in 0..<3 { pixels[j + k] = UInt8(min(255, Int(top[i + k]) + Int(pixels[j + k]) * (255 - a) / 255)) }
        } }
    }
}

typealias Leaving = NoticeStickerMotion.Leaving
/// The two studies and today's.
let ways: [(name: String, how: Leaving?)] = [("1  Lets go", .letsGo), ("2  Lifts off", .liftsOff), ("3  Today's", nil)]

func motion(_ seed: UInt64, dark: Bool) -> NoticeStickerMotion {
    NoticeStickerMotion(
        area: SIMD2(Float(area.width), Float(area.height)), sheet: SIMD2(Float(card.width), Float(card.height)), radius: Float(radius),
        middle: SIMD2(Float(cardMiddle.x - area.width / 2), Float(cardMiddle.y - area.height / 2)), isDark: dark, seed: seed
    )
}

/// `t` seconds after it began to go: what to draw and how far down its area has gone.
func going(_ how: Leaving?, _ t: Double, _ m: NoticeStickerMotion) -> (NoticeStickerUniforms, Float)? {
    let old = NoticeStickerMotion.oldest
    if t < 0 { return (m.uniforms(.rest, age: old), 0) }
    guard let how else { return t < NoticeStickerMotion.fallTime ? (m.uniforms(.fall(t), age: old), 0) : nil }
    return t < NoticeStickerMotion.leaveTime(how) ? (m.uniforms(.leave(how, t), age: old), NoticeStickerMotion.carry(how, t)) : nil
}

let before = 1.0, after = 0.7
func film(dark: Bool) async throws {
    let url = out.appendingPathComponent("leaving-\(dark ? "dark" : "light").mp4")
    let writer = try AVAssetWriter(url: url, fileType: .mp4)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: w, AVVideoHeightKey: full,
        AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 30_000_000],
    ])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: full,
    ])
    writer.add(input)
    writer.startWriting()
    writer.startSession(atSourceTime: .zero)
    var frame = 0
    for (n, way) in ways.enumerated() { for speed in [1.0, 0.25] {
        gpu.removeAll()
        // Each way with its own sticker, the same one at both speeds.
        let m = motion([UInt64(11), 24, 35][n], dark: dark), back = page(dark: dark, label: way.name + (speed < 1 ? ", quarter speed" : ""))
        let length = way.how.map { NoticeStickerMotion.leaveTime($0) } ?? NoticeStickerMotion.fallTime
        for k in 0..<Int((before + length / speed + after) * 120) {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
            CVPixelBufferLockBaseAddress(buffer!, [])
            let now = going(way.how, (Double(k) / 120 - before) * speed, m)
            render(now?.0, over: back, down: now?.1 ?? 0, into: CVPixelBufferGetBaseAddress(buffer!)!.assumingMemoryBound(to: UInt8.self), row: CVPixelBufferGetBytesPerRow(buffer!))
            CVPixelBufferUnlockBaseAddress(buffer!, [])
            adaptor.append(buffer!, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 120))
            frame += 1
        }
        let moving = gpu.dropFirst(120).sorted()
        print(way.name, speed, String(format: "gpu ms middle %.2f, worst of a hundred %.2f", moving[moving.count / 2], moving[moving.count * 99 / 100]))
    } }
    input.markAsFinished()
    await writer.finishWriting()
    if let e = writer.error { print("film", e) }
}

try? FileManager.default.removeItem(at: out)
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
for dark in [false, true] { for (n, way) in ways.enumerated() {
    let back = page(dark: dark)
    for k in 0..<10 {
        let c = page(dark: dark), now = going(way.how, Double(k) * 0.06, motion(11, dark: dark))
        render(now?.0, over: back, down: now?.1 ?? 0, into: c.data!.assumingMemoryBound(to: UInt8.self), row: c.bytesPerRow)
        let png = NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!
        try png.write(to: out.appendingPathComponent("\(n + 1)-\(dark ? "dark" : "light")-\(k).png"))
    }
} }
if !CommandLine.arguments.contains("stills") {
    try await film(dark: false)
    try await film(dark: true)
}
