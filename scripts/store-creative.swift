// The App Store's creative assets (iOS 27 and later): the product page header and the search
// results asset. Opaque RGB PNGs at exactly Apple's sizes, everything that matters inside Apple's
// art safe area (App Store Connect Help, "Creative assets specifications", read 2026-12-07).
//
//   swift scripts/store-creative.swift <out dir> <capture.png> [--guides]
//
// header.png   3840x1646 (21:9). The dawn of the mark (Brand/identity.md), full bleed: the sky,
//              the sun rising over the deep-blue planet's mint rim, and the headline in New York
//              on Paper, one word on the Coral underline. Brand, not interface (Apple: "express
//              your brand").
// search.png   3840x2560 (3:2). Paper, the headline in ink, and Plain itself below it: the
//              capture (a landscape screenshot: the Duo's turned inner capture from
//              scripts/store-shots.sh, its toolbar row cut off) with its tab and page inside the safe area, dissolving
//              into the paper below it (Apple: "state the obvious", "show the firsthand experience").
// --guides     also writes *-guides.png with Apple's art safe area outlined, for review only.
//
// Headlines live in scripts/store-creative.json (`*word*` gets the underline). macOS only
// (AppKit for the system serif). docs/app-store-submission.md, "Header and search results".
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let args = CommandLine.arguments
guard args.count >= 3 else {
    FileHandle.standardError.write(Data("usage: store-creative.swift <out dir> <capture.png> [--guides]\n".utf8))
    exit(2)
}
let outDir = URL(fileURLWithPath: args[1])
let capturePath = args[2]
let guides = args.contains("--guides")
let copy = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().appendingPathComponent("store-creative.json"))) as! [String: Any]
func headline(_ key: String) -> String { ((copy[key] as! [String: Any])["headline"] as! String) }

// MARK: Colors (Brand/identity.md, DesignSystem/BrandArt.swift, SunArt.swift)

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let paper = rgb(0xFFF6E6), ink = rgb(0x0A2133), coral = rgb(0xFF6E5E)

// MARK: Canvas

/// A top-left-origin RGB canvas, with no alpha (App Store Connect refuses it).
func canvas(_ w: Int, _ h: Int) -> CGContext {
    let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    c.translateBy(x: 0, y: CGFloat(h))
    c.scaleBy(x: 1, y: -1)
    c.interpolationQuality = .high
    return c
}

func linear(_ c: CGContext, _ colors: [CGColor], _ locations: [CGFloat], from: CGPoint, to: CGPoint) {
    let g = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: locations)!
    c.drawLinearGradient(g, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}

/// A radial gradient stretched to an ellipse of half sizes `rx`, `ry`.
func ellipse(_ c: CGContext, center: CGPoint, rx: CGFloat, ry: CGFloat, _ colors: [CGColor], _ locations: [CGFloat]) {
    let g = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: locations)!
    c.saveGState()
    c.translateBy(x: center.x, y: center.y)
    c.scaleBy(x: rx, y: ry)
    c.drawRadialGradient(g, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: 1, options: [])
    c.restoreGState()
}

/// SunArt's recipe (the same stops as DesignSystem/SunArt.swift and Brand/tools/gen_icon.py):
/// the horizon's haze, then the disc with its coral corona.
/// `glow` scales the corona and the haze, as SunArt.Colors.glow does.
func sun(_ c: CGContext, center: CGPoint, radius: CGFloat, glow: CGFloat = 1) {
    struct RGBA { var r, g, b, a: CGFloat
        init(_ hex: UInt32, _ a: CGFloat = 1) { r = CGFloat((hex >> 16) & 0xFF) / 255; g = CGFloat((hex >> 8) & 0xFF) / 255; b = CGFloat(hex & 0xFF) / 255; self.a = a }
        init(r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) { self.r = r; self.g = g; self.b = b; self.a = a }
        func mix(_ o: RGBA, _ t: CGFloat) -> RGBA { RGBA(r: r + (o.r - r) * t, g: g + (o.g - g) * t, b: b + (o.b - b) * t, a: a + (o.a - a) * t) }
        func alpha(_ v: CGFloat) -> RGBA { RGBA(r: r, g: g, b: b, a: v) }
        var cg: CGColor { CGColor(colorSpace: space, components: [r, g, b, a])! }
    }
    let core = RGBA(0xFFF8E8), middle = RGBA(0xFF9A78), edge = RGBA(0xFF5A4C)
    let reach: CGFloat = 2.4
    // The haze: an ellipse 1.7 times wider than tall, a soft bell.
    let hazeColor = core.mix(middle, 0.2)
    let falloff: [(CGFloat, CGFloat)] = [(0, 1.0), (0.15, 0.8), (0.35, 0.45), (0.6, 0.17), (0.82, 0.05), (1, 0)]
    let hr = radius * 3.45
    ellipse(c, center: center, rx: hr * 1.7, ry: hr, falloff.map { hazeColor.alpha($0.1 * glow).cg }, falloff.map(\.0))
    // The disc darkens toward its rim, then melts into the corona.
    let centre = core.mix(middle, 0.4), rim = middle.mix(edge, 0.85), bloom = core.mix(middle, 0.2)
    func limb(_ x: CGFloat) -> RGBA {
        let t = 1 - (max(0, 1 - x * x)).squareRoot()
        return t < 0.3 ? centre.mix(middle, t / 0.3) : middle.mix(rim, (t - 0.3) / 0.7)
    }
    var colors: [CGColor] = [], locations: [CGFloat] = []
    for x: CGFloat in [0, 0.35, 0.6, 0.78, 0.9, 0.97, 0.99] { colors.append(limb(x).alpha(1).cg); locations.append(x / reach) }
    for (x, o) in [(1.0, 0.9), (1.03, 0.39), (1.1, 0.23), (1.3, 0.125), (1.6, 0.055), (1.95, 0.017), (reach, 0)] as [(CGFloat, CGFloat)] {
        colors.append(rim.mix(bloom, min(1, (x - 1) / 0.3) * 0.8).alpha(x == 1 ? o : o * glow).cg); locations.append(x / reach)
    }
    let g = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: locations)!
    c.drawRadialGradient(g, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius * reach, options: [])
}

/// The headline in New York semibold, centered on `center`, with the `*word*` on a rounded Coral
/// bar below its descenders (the store screenshots' and plainbrowser.com's style).
func drawHeadline(_ c: CGContext, _ raw: String, size: CGFloat, color: CGColor, center: CGPoint, width: CGFloat) {
    let base = NSFont.systemFont(ofSize: size, weight: .semibold)
    let font = base.fontDescriptor.withDesign(.serif).flatMap { NSFont(descriptor: $0, size: size) } ?? base
    let style = NSMutableParagraphStyle()
    style.alignment = .center
    style.lineHeightMultiple = 1.04
    let plain = raw.replacingOccurrences(of: "*", with: "")
    let text = NSAttributedString(string: plain, attributes: [.font: font, .foregroundColor: NSColor(cgColor: color)!, .paragraphStyle: style, .kern: -0.01 * size])
    var marked: NSRange?
    if let open = raw.firstIndex(of: "*"), let close = raw[raw.index(after: open)...].firstIndex(of: "*") {
        marked = NSRange(location: raw.distance(from: raw.startIndex, to: open), length: raw.distance(from: raw.index(after: open), to: close))
    }
    let storage = NSTextStorage(attributedString: text)
    let layout = NSLayoutManager()
    let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
    container.lineFragmentPadding = 0
    layout.addTextContainer(container)
    storage.addLayoutManager(layout)
    let glyphs = layout.glyphRange(for: container)
    let used = layout.usedRect(for: container)
    let origin = CGPoint(x: center.x - width / 2, y: center.y - used.height / 2)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: true)
    c.saveGState()
    c.translateBy(x: origin.x, y: origin.y)
    if let marked {
        let markedGlyphs = layout.glyphRange(forCharacterRange: marked, actualCharacterRange: nil)
        layout.enumerateLineFragments(forGlyphRange: markedGlyphs) { fragment, _, _, lineGlyphs, _ in
            let part = NSIntersectionRange(lineGlyphs, markedGlyphs)
            guard part.length > 0 else { return }
            let box = layout.boundingRect(forGlyphRange: part, in: container)
            let baseline = fragment.minY + layout.location(forGlyphAt: part.location).y
            let thickness = size * 0.075
            let bar = CGRect(x: box.minX + size * 0.02, y: baseline + size * 0.17, width: box.width - size * 0.04, height: thickness)
            c.addPath(CGPath(roundedRect: bar, cornerWidth: thickness / 2, cornerHeight: thickness / 2, transform: nil))
            c.setFillColor(coral)
            c.fillPath()
        }
    }
    layout.drawGlyphs(forGlyphRange: glyphs, at: .zero)
    c.restoreGState()
    NSGraphicsContext.restoreGraphicsState()
}

/// Adds ±1 level of noise per channel, so the long, soft gradients don't band in 8 bits.
func dither(_ c: CGContext) {
    guard let data = c.data else { return }
    let p = data.bindMemory(to: UInt8.self, capacity: c.bytesPerRow * c.height)
    var seed: UInt64 = 0x9E3779B97F4A7C15
    for y in 0..<c.height {
        for x in 0..<c.width {
            let i = y * c.bytesPerRow + x * 4
            for k in 0..<3 {
                seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17
                let n = Int(seed % 3) - 1
                p[i + k] = UInt8(clamping: Int(p[i + k]) + n)
            }
        }
    }
}

func write(_ c: CGContext, _ name: String, safe: CGRect) {
    let image = c.makeImage()!
    func save(_ img: CGImage, _ file: String) {
        let url = outDir.appendingPathComponent(file)
        let d = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(d, img, nil)
        guard CGImageDestinationFinalize(d) else { exit(1) }
        print("\(url.path) \(img.width)x\(img.height)")
    }
    save(image, "\(name).png")
    guard guides else { return }
    let g = canvas(c.width, c.height)
    g.saveGState(); g.translateBy(x: 0, y: CGFloat(c.height)); g.scaleBy(x: 1, y: -1)
    g.draw(image, in: CGRect(x: 0, y: 0, width: c.width, height: c.height))
    g.restoreGState()
    g.setFillColor(rgb(0x000000, 0.35))
    g.addRect(CGRect(x: 0, y: 0, width: c.width, height: c.height)); g.addRect(safe)
    g.fillPath(using: .evenOdd)
    g.setStrokeColor(rgb(0x00FF00)); g.setLineWidth(6); g.stroke(safe)
    save(g.makeImage()!, "\(name)-guides.png")
}

try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

// MARK: Header, 3840x1646, art safe area 1646x661 at (1097, 493)

do {
    let W: CGFloat = 3840, H: CGFloat = 1646
    let safe = CGRect(x: 1097, y: 493, width: 1646, height: 661)
    let c = canvas(Int(W), Int(H))
    // The horizon sits low in the safe area, so the sun's disc is inside it on every crop.
    let horizon = safe.maxY - 92
    // The sky: the splash's night at the very top, the icon's dawn, peach at the horizon.
    linear(c, [rgb(0x15125A), rgb(0x3A2FCF), rgb(0x3F86FF), rgb(0xFFC08E)], [0, 0.30, 0.72, 1],
           from: CGPoint(x: 0, y: 0), to: CGPoint(x: 0, y: horizon))
    // The icon's glow: warm light low across the sky, widest along the horizon.
    ellipse(c, center: CGPoint(x: W / 2, y: horizon), rx: 1900, ry: 620,
            [rgb(0xFFE5D2, 0.85), rgb(0xFFE5D2, 0.55), rgb(0xFFE5D2, 0.22), rgb(0xFFE5D2, 0.06), rgb(0xFFE5D2, 0)], [0, 0.18, 0.45, 0.75, 1])
    // The sun, just risen. At this size the full corona reads as a blur, so it is held back.
    let sunRadius: CGFloat = 100
    sun(c, center: CGPoint(x: W / 2, y: horizon - sunRadius * 0.42), radius: sunRadius, glow: 0.45)
    // The planet: a vast circle whose top is the horizon, its thin mint atmosphere, Night Lagoon below.
    let R: CGFloat = 9000
    let planetCenter = CGPoint(x: W / 2, y: horizon + R)
    let planet = CGPath(ellipseIn: CGRect(x: planetCenter.x - R, y: planetCenter.y - R, width: 2 * R, height: 2 * R), transform: nil)
    c.saveGState()
    c.setShadow(offset: .zero, blur: 10, color: rgb(0x9CFFE8, 0.6))
    c.addPath(CGPath(ellipseIn: CGRect(x: planetCenter.x - R - 4, y: planetCenter.y - R - 4, width: 2 * R + 8, height: 2 * R + 8), transform: nil))
    c.setFillColor(rgb(0x9CFFE8, 0.85))
    c.fillPath()
    c.restoreGState()
    c.saveGState()
    c.addPath(planet)
    c.clip()
    linear(c, [rgb(0x1B2A8F), rgb(0x141B6A), rgb(0x121552)], [0, 0.35, 1], from: CGPoint(x: 0, y: horizon), to: CGPoint(x: 0, y: H))
    // Dawn light grazing the planet's near side, under the sun.
    ellipse(c, center: CGPoint(x: W / 2, y: horizon), rx: 1100, ry: 150, [rgb(0x3F86FF, 0.30), rgb(0x3F86FF, 0)], [0, 1])
    c.restoreGState()
    drawHeadline(c, headline("header"), size: 150, color: paper, center: CGPoint(x: W / 2, y: safe.minY + 150), width: safe.width)
    dither(c)
    write(c, "header", safe: safe)
}

// MARK: Search results, 3840x2560, art safe area 2168x1030 at (836, 765)

do {
    let W: CGFloat = 3840, H: CGFloat = 2560
    let safe = CGRect(x: 836, y: 765, width: 2168, height: 1030)
    guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: capturePath) as CFURL, nil),
          let full = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
        FileHandle.standardError.write(Data("store-creative: can't read \(capturePath)\n".utf8))
        exit(1)
    }
    // The capture's top rows to leave out (store-creative.json, "captureTop"): the toolbar row,
    // whose field names the site's host and whose status time and Wi-Fi ring are screen chrome.
    let dropTop = ((copy["search"] as! [String: Any])["captureTop"] as? Int) ?? 0
    let capture = full.cropping(to: CGRect(x: 0, y: dropTop, width: full.width, height: full.height - dropTop))!
    guard capture.width > capture.height else {
        FileHandle.standardError.write(Data("store-creative: the capture must be landscape (the Duo's turned capture)\n".utf8))
        exit(2)
    }
    // Paper, with the screenshots' faint warm fall, and the dawn's haze held far back behind the shot.
    func field(_ c: CGContext) {
        c.setFillColor(paper)
        c.fill(CGRect(x: 0, y: 0, width: W, height: H))
        linear(c, [rgb(0xFFE4CC, 0), rgb(0xFFE4CC, 0.6)], [0, 1], from: CGPoint(x: 0, y: H * 0.35), to: CGPoint(x: 0, y: H))
        ellipse(c, center: CGPoint(x: W / 2, y: safe.maxY), rx: 2100, ry: 900, [rgb(0xFFC08E, 0.30), rgb(0xFFC08E, 0.10), rgb(0xFFC08E, 0)], [0, 0.5, 1])
    }
    let c = canvas(Int(W), Int(H))
    field(c)
    // The headline, one line across the top of the safe area.
    let size: CGFloat = 140
    drawHeadline(c, headline("search"), size: size, color: ink, center: CGPoint(x: W / 2, y: safe.minY + 88), width: safe.width)
    // The capture: its tab and the top of the page in the safe area, the rest running on
    // below it and dissolving into the paper, for screens that show more of the canvas.
    let width = safe.width - 48
    let height = (width * CGFloat(capture.height) / CGFloat(capture.width)).rounded()
    let shot = CGRect(x: ((W - width) / 2).rounded(), y: safe.minY + 220, width: width.rounded(), height: height)
    let radius = min(shot.width, shot.height) * 0.045
    let path = CGPath(roundedRect: shot, cornerWidth: radius, cornerHeight: radius, transform: nil)
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: 18), blur: 80, color: rgb(0x0A2133, 0.16))
    c.addPath(path); c.setFillColor(paper); c.fillPath()
    c.restoreGState()
    c.saveGState()
    c.addPath(path); c.clip()
    // CG draws images bottom-up: flip locally so the capture lands upright.
    c.translateBy(x: shot.minX, y: shot.maxY); c.scaleBy(x: 1, y: -1)
    c.draw(capture, in: CGRect(x: 0, y: 0, width: shot.width, height: shot.height))
    c.restoreGState()
    c.addPath(path)
    c.setStrokeColor(rgb(0x0A2133, 0.10)); c.setLineWidth(4); c.strokePath()
    // Below the safe area the field comes back over the capture, so it dissolves into the paper.
    let fadeTop = safe.maxY + 80
    let backdrop = canvas(Int(W), Int(H))
    field(backdrop)
    let mask = CGContext(data: nil, width: Int(W), height: Int(H), bitsPerComponent: 8, bytesPerRow: 0,
                         space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
    mask.translateBy(x: 0, y: H); mask.scaleBy(x: 1, y: -1)
    let ramp = CGGradient(colorsSpace: CGColorSpaceCreateDeviceGray(), colors: [CGColor(gray: 0, alpha: 1), CGColor(gray: 1, alpha: 1)] as CFArray, locations: [0, 1])!
    mask.drawLinearGradient(ramp, start: CGPoint(x: 0, y: fadeTop), end: CGPoint(x: 0, y: min(shot.maxY - 120, fadeTop + 380)), options: [.drawsAfterEndLocation])
    c.saveGState()
    c.translateBy(x: 0, y: H); c.scaleBy(x: 1, y: -1)
    c.clip(to: CGRect(x: 0, y: 0, width: W, height: H), mask: mask.makeImage()!)
    c.draw(backdrop.makeImage()!, in: CGRect(x: 0, y: 0, width: W, height: H))
    c.restoreGState()
    dither(c)
    write(c, "search", safe: safe)
}
