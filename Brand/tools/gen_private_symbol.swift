// Draws the private symbols: Plain's P with a closed eye in its window ("Plain isn't looking"),
// as custom SF Symbols in nine weights and three scales, so they line up with text, follow
// Dynamic Type and work in menus, widgets and controls (docs/decisions.md, "Private in Pine, with
// its own mark").
//
//   swiftc -parse-as-library -o /tmp/gen Brand/tools/gen_private_symbol.swift && /tmp/gen <Symbols.xcassets> [preview.png]
//
// The catalog is Packages/PlainKit/Sources/DesignSystem/Resources/Symbols.xcassets. Coordinates
// are a symbol template's: a 100 pt font, the baseline at 0, y down, cap height 70.459.
import AppKit

enum Symbol: String, CaseIterable {
    /// Toward private: a menu item, a button.
    case outline = "plain.private"
    /// Private as a state: the address, a card, a switch that is on.
    case fill = "plain.private.fill"
    /// Leaving private: the eye opens again. (A slash over the closed eye turned to noise at 17 pt.)
    case leave = "plain.private.leave"
}

let capHeight: CGFloat = 70.459
/// The outline's stroke at the small scale, near the system's own symbols.
let weights: [(name: String, stroke: CGFloat)] = [
    ("Ultralight", 2.2), ("Thin", 3.6), ("Light", 5.4), ("Regular", 7.2), ("Medium", 8.3),
    ("Semibold", 9.6), ("Bold", 11.2), ("Heavy", 13), ("Black", 15),
]
/// The system's scales: how much larger the drawing is, and how much heavier its stroke.
let scales: [(name: String, size: CGFloat, stroke: CGFloat, baseline: CGFloat)] = [
    ("S", 1, 1, 696), ("M", 1.264, 1.18, 1126), ("L", 1.61, 1.42, 1556),
]

func stroked(_ path: CGPath, _ width: CGFloat) -> CGPath {
    path.copy(strokingWithWidth: width, lineCap: .round, lineJoin: .round, miterLimit: 4).normalized(using: .winding)
}

func draw(_ symbol: Symbol, stroke w: CGFloat, size: CGFloat) -> CGPath {
    // The P: the mark's ring (MarkGeometry) with its stem on the left edge, dropped further than
    // the mark's so the letter reads at 11 pt.
    let height = 97 * size, half = w / 2
    let outer = height / 2.36, r = outer - half
    let top = -capHeight / 2 - height / 2, foot = top + height - half
    let c = CGPoint(x: outer, y: top + outer)
    let left = c.x - r, right = left + max(0.46 * outer, w + 0.12 * outer)
    let body = CGMutablePath()
    body.move(to: CGPoint(x: left, y: foot))
    body.addLine(to: CGPoint(x: left, y: c.y))
    body.addArc(center: c, radius: r, startAngle: .pi, endAngle: .pi / 2 + asin((c.x - right) / r), clockwise: false)
    body.addLine(to: CGPoint(x: right, y: foot))
    body.closeSubpath()
    let ring = stroked(body, w)

    // The eye never gets heavier than its window can hold.
    let line = min(w * 0.95, 10 * size)
    let eye: CGPath
    if symbol == .leave {
        let across = r * 0.56 - line * 0.12, up = r * 0.7
        let lids = CGMutablePath()
        lids.move(to: CGPoint(x: c.x - across, y: c.y))
        lids.addQuadCurve(to: CGPoint(x: c.x + across, y: c.y), control: CGPoint(x: c.x, y: c.y - up))
        lids.addQuadCurve(to: CGPoint(x: c.x - across, y: c.y), control: CGPoint(x: c.x, y: c.y + up))
        lids.closeSubpath()
        let p = max(r * 0.13, line * 0.5)
        eye = stroked(lids, line).union(CGPath(ellipseIn: CGRect(x: c.x - p, y: c.y - p, width: 2 * p, height: 2 * p), transform: nil))
    } else {
        // The lid: a wide, shallow arc, two thirds of the bowl, its middle low, and three short,
        // thinner lashes. Without them it reads as a smile; longer and as thick as the lid they
        // closed up at 13 pt and read as a moustache. The start screen's mark draws the same eye
        // (`MarkView`).
        let thin = line * 0.86, across = r * 0.64, sag = r * 0.22
        let radius = (across * across + sag * sag) / (2 * sag)
        let center = CGPoint(x: c.x, y: c.y + r * 0.06 - radius)
        let spread = asin(across / radius)
        let lid = CGMutablePath()
        lid.addArc(center: center, radius: radius, startAngle: .pi / 2 + spread, endAngle: .pi / 2 - spread, clockwise: true)
        var shape = stroked(lid, thin)
        for share: CGFloat in [-0.62, 0, 0.62] {
            let at = spread * share, lean = at * 1.1
            let from = CGPoint(x: center.x + radius * sin(at), y: center.y + radius * cos(at))
            let length = r * 0.17 + thin / 2
            let lash = CGMutablePath()
            lash.move(to: from)
            lash.addLine(to: CGPoint(x: from.x + sin(lean) * length, y: from.y + cos(lean) * length))
            shape = shape.union(stroked(lash, thin * 0.72))
        }
        eye = shape
    }
    return symbol == .fill ? ring.union(body).subtracting(eye) : ring.union(eye)
}

func svg(_ path: CGPath) -> String {
    var out = ""
    func n(_ v: CGFloat) -> String { String(format: "%.3f", v) }
    func p(_ q: CGPoint) -> String { n(q.x) + " " + n(q.y) }
    path.applyWithBlock { e in
        let q = e.pointee.points
        switch e.pointee.type {
        case .moveToPoint: out += "M" + p(q[0])
        case .addLineToPoint: out += "L" + p(q[0])
        case .addQuadCurveToPoint: out += "Q" + p(q[0]) + " " + p(q[1])
        case .addCurveToPoint: out += "C" + p(q[0]) + " " + p(q[1]) + " " + p(q[2])
        case .closeSubpath: out += "Z"
        @unknown default: break
        }
    }
    return out
}

func template(_ symbol: Symbol) -> String {
    var guides = "", symbols = ""
    for s in scales {
        for (id, y) in [("Baseline", s.baseline), ("Capline", s.baseline - capHeight)] {
            guides += "  <line id=\"\(id)-\(s.name)\" style=\"fill:none;stroke:#27AAE1;stroke-width:0.5\" x1=\"263\" x2=\"3036\" y1=\"\(y)\" y2=\"\(y)\"/>\n"
        }
        for (i, weight) in weights.enumerated() {
            let path = draw(symbol, stroke: weight.stroke * s.stroke, size: s.size)
            let width = path.boundingBoxOfPath.maxX, x = 410 + CGFloat(i) * 297 - width / 2, margin = 4 * s.size
            for (side, at) in [("left", x - margin), ("right", x + width + margin)] {
                guides += "  <line id=\"\(side)-margin-\(weight.name)-\(s.name)\" style=\"fill:none;stroke:#00AEEF;stroke-width:0.5\" x1=\"\(at)\" x2=\"\(at)\" y1=\"\(s.baseline - 95)\" y2=\"\(s.baseline + 24)\"/>\n"
            }
            symbols += "  <g id=\"\(weight.name)-\(s.name)\" transform=\"matrix(1 0 0 1 \(x) \(s.baseline))\">\n   <path d=\"\(svg(path))\"/>\n  </g>\n"
        }
    }
    return """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.1//EN" "http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd">
    <svg version="1.1" xmlns="http://www.w3.org/2000/svg" width="3300" height="2200">
     <g id="Notes">
      <rect id="artboard" style="fill:white;opacity:1" width="3300" height="2200" x="0" y="0"/>
      <text id="template-version" style="stroke:none;fill:black;font-family:sans-serif;font-size:13;text-anchor:end;" transform="matrix(1 0 0 1 3036 1933)">Template v.3.0</text>
      <text id="descriptive-name" style="stroke:none;fill:black;font-family:sans-serif;font-size:13;text-anchor:end;" transform="matrix(1 0 0 1 3036 1953)">Generated by Brand/tools/gen_private_symbol.swift: \(symbol.rawValue)</text>
     </g>
     <g id="Guides">
    \(guides) </g>
     <g id="Symbols">
    \(symbols) </g>
    </svg>

    """
}

func preview(to path: String) {
    let width = 1240, row = 150, height = row * Symbol.allCases.count
    let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    context.setFillColor(CGColor(srgbRed: 16 / 255, green: 37 / 255, blue: 31 / 255, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: 1, y: -1)
    context.setFillColor(CGColor(srgbRed: 166 / 255, green: 230 / 255, blue: 207 / 255, alpha: 1))
    for (i, symbol) in Symbol.allCases.enumerated() {
        var x: CGFloat = 20
        func add(_ points: CGFloat, _ weight: Int) {
            let drawing = draw(symbol, stroke: weights[weight].stroke, size: 1), k = points * 3 / 100
            context.saveGState()
            context.translateBy(x: x, y: CGFloat(i * row) + 95)
            context.scaleBy(x: k, y: k)
            context.addPath(drawing)
            context.fillPath()
            context.restoreGState()
            x += drawing.boundingBox.width * k + 22
        }
        // Real 3x pixels: large, then 28, 22, 17, 13 and 11 pt, then every weight at 17 pt.
        add(38, 3)
        for points: CGFloat in [28, 22, 17, 13, 11] { add(points, 3) }
        x += 30
        for weight in weights.indices { add(17, weight) }
    }
    let data = NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
    try! data.write(to: URL(fileURLWithPath: path))
}

@main struct Generator {
    static func main() throws {
        let catalog = URL(fileURLWithPath: CommandLine.arguments[1])
        let info = "\"info\" : { \"author\" : \"xcode\", \"version\" : 1 }"
        for symbol in Symbol.allCases {
            let set = catalog.appendingPathComponent(symbol.rawValue + ".symbolset")
            try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
            try template(symbol).write(to: set.appendingPathComponent(symbol.rawValue + ".svg"), atomically: true, encoding: .utf8)
            try "{\n  \(info),\n  \"symbols\" : [ { \"filename\" : \"\(symbol.rawValue).svg\", \"idiom\" : \"universal\" } ]\n}\n"
                .write(to: set.appendingPathComponent("Contents.json"), atomically: true, encoding: .utf8)
        }
        try "{\n  \(info)\n}\n".write(to: catalog.appendingPathComponent("Contents.json"), atomically: true, encoding: .utf8)
        if CommandLine.arguments.count > 2 { preview(to: CommandLine.arguments[2]) }
    }
}
