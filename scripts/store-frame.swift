// Frames one App Store screenshot: Plain's paper, a headline in New York with one word on the
// coral underline (the intro's and plainbrowser.com's headline style: `*word*` in the copy), and
// the real capture below it with the display's rounded corners. Opaque RGB PNG at exactly the size asked for (App Store Connect refuses alpha).
//
//   swift scripts/store-frame.swift <capture.png> <out.png> <width> <height> "<headline>" [corner fraction]
//
// Run by scripts/store-shots.sh; macOS only (AppKit for the system serif).
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let args = CommandLine.arguments
guard args.count >= 6, let width = Int(args[3]), let height = Int(args[4]) else {
    FileHandle.standardError.write(Data("usage: store-frame.swift <in.png> <out.png> <width> <height> <headline> [corner]\n".utf8))
    exit(2)
}
let headline = args[5]
let cornerFraction = args.count > 6 ? Double(args[6]) ?? 0.08 : 0.08

// Brand/identity.md and plainbrowser.com: Paper, Ink, the hairline.
func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}
let paper = rgb(0xFFF6E6)
let ink = rgb(0x0A2133)

guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: args[1]) as CFURL, nil),
      let capture = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
    FileHandle.standardError.write(Data("store-frame: can't read \(args[1])\n".utf8))
    exit(1)
}

let W = CGFloat(width), H = CGFloat(height)
let landscape = W > H
guard let context = CGContext(
    data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
) else { exit(1) }

// Paper, with the faintest warm fall toward the bottom (the site's dawn, held back).
context.setFillColor(paper)
context.fill(CGRect(x: 0, y: 0, width: W, height: H))
let fall = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [rgb(0xFFE4CC, 0.55), rgb(0xFFF6E6, 0)] as CFArray, locations: [0, 1])!
context.drawLinearGradient(fall, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: H * 0.45), options: [])

// The headline: New York semibold, centered, up to two lines.
let short = min(W, H)
let fontSize = (landscape ? 0.056 : 0.068) * short
let base = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
let font = base.fontDescriptor.withDesign(.serif).flatMap { NSFont(descriptor: $0, size: fontSize) } ?? base
let style = NSMutableParagraphStyle()
style.alignment = .center
style.lineHeightMultiple = 1.04
// `*word*` marks the word that gets the coral underline (Curl Coral, Brand/identity.md).
let plainHeadline = headline.replacingOccurrences(of: "*", with: "")
let text = NSMutableAttributedString(string: plainHeadline, attributes: [
    .font: font, .foregroundColor: NSColor(cgColor: ink)!, .paragraphStyle: style, .kern: -0.01 * fontSize,
])
var marked: NSRange?
if let open = headline.firstIndex(of: "*"), let close = headline[headline.index(after: open)...].firstIndex(of: "*") {
    let start = headline.distance(from: headline.startIndex, to: open)
    marked = NSRange(location: start, length: headline.distance(from: headline.index(after: open), to: close))
}
let textWidth = W * (landscape ? 0.70 : 0.84)
// Every frame keeps two lines' room for its headline, so a one-line headline's capture sits where
// the others' do.
let measured = text.boundingRect(with: CGSize(width: textWidth, height: H), options: [.usesLineFragmentOrigin, .usesFontLeading])
let twoLines = NSAttributedString(string: "A\nA", attributes: text.attributes(at: 0, effectiveRange: nil))
    .boundingRect(with: CGSize(width: textWidth, height: H), options: [.usesLineFragmentOrigin, .usesFontLeading])
let bounds = CGRect(x: 0, y: 0, width: measured.width, height: max(measured.height, twoLines.height))
let topMargin = H * (landscape ? 0.055 : 0.050)
let textTop = topMargin
// A one-line headline sits centered in the two lines' room.
let textRect = CGRect(x: (W - textWidth) / 2, y: H - textTop - ceil(bounds.height) + floor((bounds.height - measured.height) / 2),
                      width: textWidth, height: ceil(measured.height))
// Laid out once, drawn flipped into the text's rect, so the marked word's underline sits
// exactly under its glyphs: a rounded Coral bar a little below the baseline.
let storage = NSTextStorage(attributedString: text)
let layout = NSLayoutManager()
let container = NSTextContainer(size: CGSize(width: textWidth, height: .greatestFiniteMagnitude))
container.lineFragmentPadding = 0
layout.addTextContainer(container)
storage.addLayoutManager(layout)
NSGraphicsContext.saveGraphicsState()
context.saveGState()
context.translateBy(x: textRect.minX, y: textRect.maxY)
context.scaleBy(x: 1, y: -1)
NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
let glyphs = layout.glyphRange(for: container)
if let marked {
    let markedGlyphs = layout.glyphRange(forCharacterRange: marked, actualCharacterRange: nil)
    layout.enumerateLineFragments(forGlyphRange: markedGlyphs) { fragment, _, _, lineGlyphs, _ in
        let part = NSIntersectionRange(lineGlyphs, markedGlyphs)
        guard part.length > 0 else { return }
        var box = layout.boundingRect(forGlyphRange: part, in: container)
        let baseline = fragment.minY + layout.location(forGlyphAt: part.location).y
        let thickness = fontSize * 0.075
        // Below the descenders (g, y, p), as the site's underline sits.
        box = CGRect(x: box.minX + fontSize * 0.02, y: baseline + fontSize * 0.17, width: box.width - fontSize * 0.04, height: thickness)
        let bar = CGPath(roundedRect: box, cornerWidth: thickness / 2, cornerHeight: thickness / 2, transform: nil)
        context.addPath(bar)
        context.setFillColor(rgb(0xFF6E5E))
        context.fillPath()
    }
}
layout.drawGlyphs(forGlyphRange: glyphs, at: .zero)
context.restoreGState()
NSGraphicsContext.restoreGraphicsState()

// The capture: as large as fits under the headline, centered, bottom margin as the sides'.
let gap = H * (landscape ? 0.040 : 0.032)
let available = CGSize(width: W * (landscape ? 0.86 : 0.84), height: H - textTop - ceil(bounds.height) - gap - H * (landscape ? 0.05 : 0.035))
let cw = CGFloat(capture.width), ch = CGFloat(capture.height)
let scale = min(available.width / cw, available.height / ch)
let size = CGSize(width: (cw * scale).rounded(), height: (ch * scale).rounded())
let topOfShot = H - textTop - ceil(bounds.height) - gap
let shot = CGRect(x: ((W - size.width) / 2).rounded(), y: (topOfShot - size.height).rounded(), width: size.width, height: size.height)
let radius = min(size.width, size.height) * cornerFraction
let path = CGPath(roundedRect: shot, cornerWidth: radius, cornerHeight: radius, transform: nil)

// A soft lift under it, then the picture, then the paper cards' hairline edge.
context.saveGState()
context.setShadow(offset: CGSize(width: 0, height: -short * 0.010), blur: short * 0.035, color: rgb(0x0A2133, 0.14))
context.addPath(path)
context.setFillColor(paper)
context.fillPath()
context.restoreGState()
context.saveGState()
context.addPath(path)
context.clip()
context.interpolationQuality = .high
context.draw(capture, in: shot)
context.restoreGState()
context.addPath(path)
context.setStrokeColor(rgb(0x0A2133, 0.10))
context.setLineWidth(max(1, short * 0.0015))
context.strokePath()

guard let image = context.makeImage(),
      let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: args[2]) as CFURL, UTType.png.identifier as CFString, 1, nil) else { exit(1) }
CGImageDestinationAddImage(destination, image, nil)
guard CGImageDestinationFinalize(destination) else { exit(1) }
