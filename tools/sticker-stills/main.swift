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
let area = CGSize(width: 402, height: 874), card = CGSize(width: 386, height: 65), radius: CGFloat = 22, border: CGFloat = 4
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

func pipeline(_ v: String, _ f: String, _ blend: MTLBlendOperation = .add, samples: Int = 4) throws -> MTLRenderPipelineState {
    let d = MTLRenderPipelineDescriptor()
    d.vertexFunction = library.makeFunction(name: v)
    d.fragmentFunction = library.makeFunction(name: f)
    d.rasterSampleCount = samples
    d.depthAttachmentPixelFormat = .depth32Float
    let c = d.colorAttachments[0]!
    c.pixelFormat = .bgra8Unorm
    c.isBlendingEnabled = true
    c.rgbBlendOperation = blend; c.alphaBlendOperation = blend
    c.sourceRGBBlendFactor = .one; c.sourceAlphaBlendFactor = .one
    c.destinationRGBBlendFactor = .oneMinusSourceAlpha; c.destinationAlphaBlendFactor = .oneMinusSourceAlpha
    return try device.makeRenderPipelineState(descriptor: d)
}

let paperShade = try pipeline("paper_shade_vertex", "shade_fragment", .max, samples: 1), paperPipe = try pipeline("paper_vertex", "sheet_fragment", samples: 1)
let fallShade = try pipeline("paper_shade_vertex", "shade_fragment", .max), fallPipe = try pipeline("paper_vertex", "sheet_fragment")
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
let color = target(.bgra8Unorm, w, h), ms = target(.bgra8Unorm, w, h, samples: 4), depth = target(.depth32Float, w, h, samples: 4), depthOne = target(.depth32Float, w, h)
let full = Int(screen.height * scale)
var gpu: [Double] = []

/// One frame over the page, into `pixels` (BGRA, `row` bytes a row).
func render(_ uniforms: NoticeStickerUniforms?, points: [SIMD4<Float>]? = nil, falls: Bool = false, over back: CGContext, into pixels: UnsafeMutablePointer<UInt8>, row: Int) {
    for y in 0..<full { memcpy(pixels + y * row, back.data! + y * back.bytesPerRow, w * 4) }
    guard var u = uniforms else { return }
    let size = MemoryLayout<NoticeStickerUniforms>.stride
    let cb = queue.makeCommandBuffer()!
    let pass = MTLRenderPassDescriptor()
    // As in the app: one sample a pixel for the sheet that ages, four for the rest.
    let one = points != nil && !falls
    pass.colorAttachments[0].texture = one ? color : ms; pass.colorAttachments[0].resolveTexture = one ? nil : color
    pass.colorAttachments[0].loadAction = .clear; pass.colorAttachments[0].storeAction = one ? .store : .multisampleResolve
    pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
    pass.depthAttachment.texture = one ? depthOne : depth; pass.depthAttachment.loadAction = .clear; pass.depthAttachment.storeAction = .dontCare
    let enc = cb.makeRenderCommandEncoder(descriptor: pass)!
    enc.setVertexBytes(&u, length: size, index: 0); enc.setFragmentBytes(&u, length: size, index: 0)
    enc.setFragmentSamplerState(clamp, index: 0); enc.setFragmentSamplerState(tiled, index: 1)
    enc.setFragmentTexture(front, index: 0); enc.setFragmentTexture(fibers, index: 1); enc.setFragmentTexture(front, index: 2)
    enc.setFrontFacing(.clockwise)
    if let points { enc.setVertexBytes(points, length: points.count * 16, index: 1) }
    for (pipe, state) in [(points == nil ? shadePipe : one ? paperShade : fallShade, depthOff), (points == nil ? sheetPipe : one ? paperPipe : fallPipe, depthOn)] {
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
        for y in 0..<min(h, full) { for x in 0..<w {
            let i = (y * w + x) * 4, j = y * row + x * 4, a = Int(top[i + 3])
            if a == 0 { continue }
            for k in 0..<3 { pixels[j + k] = UInt8(min(255, Int(top[i + k]) + Int(pixels[j + k]) * (255 - a) / 255)) }
        } }
    }
}

func motion(_ seed: UInt64, dark: Bool) -> NoticeStickerMotion {
    NoticeStickerMotion(
        area: SIMD2(Float(area.width), Float(area.height)), sheet: SIMD2(Float(card.width), Float(card.height)), radius: Float(radius),
        middle: SIMD2(Float(cardMiddle.x - area.width / 2), Float(cardMiddle.y - area.height / 2)), isDark: dark, seed: seed
    )
}

/// One sticker's whole life: put on, lies flat, dries in the last of its stay, falls.
struct Life {
    let motion: NoticeStickerMotion, paper: NoticeStickerPaper
    static let stays = 4.0, dries = NoticeStickerMotion.stuck + stays - NoticeStickerPaper.dries
    var length: Double { Self.dries + paper.end }
    init(_ seed: UInt64, dark: Bool) {
        motion = plainMotion(seed, dark)
        paper = NoticeStickerPaper(sheet: motion.sheet, room: Float(screen.height - cardMiddle.y), seed: seed)
    }
    func draw(_ t: Double, over back: CGContext, into pixels: UnsafeMutablePointer<UInt8>, row: Int) {
        let d = t - Self.dries
        if t < 0 || t > length { return render(nil, over: back, into: pixels, row: row) }
        if t < NoticeStickerMotion.stuck { return render(motion.uniforms(.press(t)), over: back, into: pixels, row: row) }
        if d < 0 { return render(motion.uniforms(.rest), over: back, into: pixels, row: row) }
        render(motion.uniforms(leaving: paper, at: d), points: paper.points(at: d), falls: d >= NoticeStickerPaper.dries, over: back, into: pixels, row: row)
    }
}
func plainMotion(_ seed: UInt64, _ dark: Bool) -> NoticeStickerMotion { motion(seed, dark: dark) }

let seeds: [UInt64] = (CommandLine.arguments.first { $0.hasPrefix("seeds=") }?.dropFirst(6).split(separator: ",").compactMap { UInt64($0) }) ?? [1, 2, 3]

func film(dark: Bool) async throws {
    let url = out.appendingPathComponent("ages-\(dark ? "dark" : "light").mp4")
    let writer = try AVAssetWriter(url: url, fileType: .mp4)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: w, AVVideoHeightKey: full,
        AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 6_200_000],
    ])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: full,
    ])
    writer.add(input)
    writer.startWriting()
    writer.startSession(atSourceTime: .zero)
    var frame = 0
    for (n, speed) in [(0, 1.0), (1, 1.0), (2, 1.0), (0, 0.25)] {
        let life = Life(seeds[n], dark: dark), back = page(dark: dark, label: speed < 1 ? "Quarter speed" : "")
        for k in 0..<Int((0.5 + life.length / speed + 0.6) * 120) {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
            CVPixelBufferLockBaseAddress(buffer!, [])
            life.draw((Double(k) / 120 - 0.5) * speed, over: back, into: CVPixelBufferGetBaseAddress(buffer!)!.assumingMemoryBound(to: UInt8.self), row: CVPixelBufferGetBytesPerRow(buffer!))
            CVPixelBufferUnlockBaseAddress(buffer!, [])
            adaptor.append(buffer!, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 120))
            frame += 1
        }
    }
    input.markAsFinished()
    await writer.finishWriting()
    if let e = writer.error { print("film", e) }
}

func save(_ c: CGContext, _ name: String) throws {
    try NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!.write(to: out.appendingPathComponent(name))
}

try? FileManager.default.removeItem(at: out)
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

// What it costs: solving once, and a frame of it beside a frame of a throw.
var solving: [Double] = []
for seed in 1...20 as ClosedRange<UInt64> {
    let start = CACurrentMediaTime()
    let paper = NoticeStickerPaper(sheet: SIMD2(386, 65), room: 775.5, seed: seed)
    solving.append((CACurrentMediaTime() - start) * 1000)
    let fails = Int(NoticeStickerPaper.dries * 120), alone = paper.glue.firstIndex { $0 <= 1 } ?? 0
    print(String(format: "seed %d free %.2f end %.2f, off the screen %.2f s after; loose by drying %d, peel %.2f s, its last corner alone %.2f s", Int(seed), paper.free,
                 paper.end, paper.end - paper.free, 231 - paper.glue[fails], paper.free - NoticeStickerPaper.dries, paper.free - Double(alone + 1) / 120))
    var csv = "t,x,y,z,height,glue\n"
    for k in 0..<paper.middle.count { let m = paper.middle[k]; csv += "\(Double(k + 1) / 120),\(m.x),\(m.y),\(m.z),\(paper.height[k]),\(paper.glue[k])\n" }
    try csv.write(to: out.appendingPathComponent("curve-\(seed).csv"), atomically: true, encoding: .utf8)
}
print("solve ms", solving.sorted().map { String(format: "%.1f", $0) }.joined(separator: " "))
do {
    let life = Life(seeds[0], dark: false), back = page(dark: false), c = page(dark: false), m = motion(seeds[0], dark: false)
    let pixels = c.data!.assumingMemoryBound(to: UInt8.self)
    func line(_ name: String, _ frames: Int, _ draw: (Double) -> Void) {
        gpu.removeAll()
        for _ in 0..<3 { for k in 0..<frames { draw(Double(k) / 120) } }
        let s = gpu.sorted()
        print(name, String(format: "gpu ms middle %.2f, 95th %.2f", s[s.count / 2], s[s.count * 95 / 100]))
    }
    line("thrown", 28) { render(m.uniforms(.thrown([0, -1], speed: 700, $0)), over: back, into: pixels, row: c.bytesPerRow) }
    line("ages", 156) { life.draw(Life.dries + $0, over: back, into: pixels, row: c.bytesPerRow) }
    line("falls", Int((life.paper.end - NoticeStickerPaper.dries) * 120)) { life.draw(Life.dries + NoticeStickerPaper.dries + $0, over: back, into: pixels, row: c.bytesPerRow) }
    let start = CACurrentMediaTime()
    for k in 0..<2000 { _ = life.paper.points(at: Double(k % 300) / 120) }
    print(String(format: "a frame's points %.4f ms", (CACurrentMediaTime() - start) / 2))
}

for dark in [false, true] { for (n, seed) in seeds.enumerated() {
    let life = Life(seed, dark: dark), p = life.paper, back = page(dark: dark), fails = NoticeStickerPaper.dries
    // Four of the ageing, four while the glue fails and it hangs, four in the air.
    var moments: [Double] = [0, 0.45, 0.9, 1.28]
    for k in 1...4 { moments.append(fails + (p.free - fails) * Double(k) / 4) }
    for k in 1...4 { moments.append(p.free + (p.end - p.free) * Double(k) / 4.6) }
    for (k, t) in moments.enumerated() {
        let c = page(dark: dark)
        life.draw(Life.dries + t, over: back, into: c.data!.assumingMemoryBound(to: UInt8.self), row: c.bytesPerRow)
        try save(c, "\(n + 1)-\(dark ? "dark" : "light")-\(k).png")
    }
} }
if !CommandLine.arguments.contains("stills") {
    try await film(dark: false)
    try await film(dark: true)
}
