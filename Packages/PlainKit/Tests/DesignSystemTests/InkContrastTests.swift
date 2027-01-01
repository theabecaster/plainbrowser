#if canImport(UIKit)
@testable import DesignSystem
import UIKit
import XCTest

/// 4.5:1 (WCAG AA, body text) on Paper as it is drawn: the texture averaged at glyph scale (a 3 pt
/// square, about a stroke and its counter at 17 pt), with the start screen's glow at full strength
/// on top. Also at 2.5 times the texture's strength, so a stronger paper can't quietly break it.
@MainActor
final class InkContrastTests: XCTestCase {
    private typealias RGB = (r: Double, g: Double, b: Double)

    private func traits(_ style: UIUserInterfaceStyle) -> UITraitCollection {
        UITraitCollection(userInterfaceStyle: style)
    }

    private func components(_ color: UIColor, _ traits: UITraitCollection) -> (rgb: RGB, alpha: Double) {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.resolvedColor(with: traits).getRed(&r, green: &g, blue: &b, alpha: &a)
        return ((Double(r) * 255, Double(g) * 255, Double(b) * 255), Double(a))
    }

    private func over(_ top: RGB, alpha: Double, _ bottom: RGB) -> RGB {
        (top.r * alpha + bottom.r * (1 - alpha), top.g * alpha + bottom.g * (1 - alpha), top.b * alpha + bottom.b * (1 - alpha))
    }

    private func luminance(_ c: RGB) -> Double {
        func linear(_ v: Double) -> Double {
            let s = min(max(v / 255, 0), 1)
            return s <= 0.04045 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(c.r) + 0.7152 * linear(c.g) + 0.0722 * linear(c.b)
    }

    private func contrast(_ a: RGB, _ b: RGB) -> Double {
        let (la, lb) = (luminance(a), luminance(b))
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    /// 9 px at 3x, wrapping; each pixel's distance from the sheet's mean is scaled by `strength`.
    private func boxMeans(_ sheet: PaperTexture.Sheet, strength: Double) -> [RGB] {
        let side = PaperTexture.side
        let p = PaperTexture.pixels(sheet)
        let count = Double(side * side)
        let mean = (0 ..< 3).map { c in (0 ..< side * side).reduce(0.0) { $0 + Double(p[$1 * 4 + c]) } / count }
        let box = 9
        var means: [RGB] = []
        for y in stride(from: 0, to: side, by: 3) {
            for x in stride(from: 0, to: side, by: 3) {
                var sum = [0.0, 0.0, 0.0]
                for dy in 0 ..< box {
                    for dx in 0 ..< box {
                        let i = ((y + dy) % side) * side + (x + dx) % side
                        for c in 0 ..< 3 { sum[c] += mean[c] + (Double(p[i * 4 + c]) - mean[c]) * strength }
                    }
                }
                let n = Double(box * box)
                means.append((sum[0] / n, sum[1] / n, sum[2] / n))
            }
        }
        return means
    }

    private func worstContrast(_ sheet: PaperTexture.Sheet, strength: Double) -> Double {
        let t = sheet == .coal ? PrivateLook.traits : traits(sheet == .day ? .light : .dark)
        let ink = components(Palette.inkSecondary, t)
        let glow = components(sheet == .coal ? Palette.privateGlow : Palette.startGlow, t)
        return boxMeans(sheet, strength: strength).map { paper in
            let ground = over(glow.rgb, alpha: glow.alpha, paper)
            return contrast(over(ink.rgb, alpha: ink.alpha, ground), ground)
        }.min() ?? 0
    }

    func testSecondaryInkKeepsBodyContrastOnTexturedPaper() {
        for sheet in PaperTexture.Sheet.allCases {
            for strength in [1.0, 2.5] {
                let worst = worstContrast(sheet, strength: strength)
                print("InkContrast \(sheet) x\(strength): \(String(format: "%.2f", worst))")
                XCTAssertGreaterThanOrEqual(worst, 4.5, "\(sheet) paper, texture x\(strength): \(worst)")
            }
        }
    }

    /// 4.5:1 in both themes. The glass is modeled as its tint over the page: lighter than the
    /// rendered glass by night and darker by day, so the check errs on the safe side.
    func testCardWordsKeepBodyContrastOnGlassOverAnyPage() {
        let pages: [RGB] = [(255, 255, 255), (0, 0, 0)]
        for style in [UIUserInterfaceStyle.light, .dark] {
            let t = traits(style)
            let tint = components(Palette.cardGlassTint, t)
            for page in pages {
                let glass = over(tint.rgb, alpha: tint.alpha, page)
                for (name, color) in [("label", UIColor.label), ("accentTextOnGlass", Palette.accentTextOnGlass)] {
                    let words = components(color, t)
                    let ratio = contrast(over(words.rgb, alpha: words.alpha, glass), glass)
                    print("InkContrast card \(style == .dark ? "dark" : "light") page \(Int(page.r)) \(name): \(String(format: "%.2f", ratio))")
                    XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(name) on \(style == .dark ? "dark" : "light") glass over page \(page)")
                }
            }
        }
    }

    func testSecondaryInkKeepsBodyContrastOnPrivatePaper() {
        let t = PrivateLook.traits
        let paper = components(Palette.privateBackground, t).rgb
        let glow = components(Palette.privateGlow, t)
        let ink = components(Palette.inkSecondary, t)
        for ground in [paper, over(glow.rgb, alpha: glow.alpha, paper)] {
            let ratio = contrast(over(ink.rgb, alpha: ink.alpha, ground), ground)
            print("InkContrast private: \(String(format: "%.2f", ratio))")
            XCTAssertGreaterThanOrEqual(ratio, 4.5)
        }
    }

    // MARK: Coal, the private look (docs/decisions.md, "Private in black paper")

    /// Words and live glyphs 10:1, the mark and "Private" 8:1, a glyph that cannot act 4:1. The
    /// glass is modeled as its tint over the page, with its lift.
    func testCoalKeepsItsContrastOverAnyPage() {
        let pages: [RGB] = [(255, 255, 255), (0, 0, 0)]
        for style in [UIUserInterfaceStyle.light, .dark] {
            for level in [UIAccessibilityContrast.normal, .high] {
                let t = UITraitCollection { $0.userInterfaceStyle = style; $0.accessibilityContrast = level }
                let floors = [10.0, 8.0, 7.0, 4.0]
                for (surface, tint) in [
                    ("glass", Palette.privateGlassTint), ("sheet", Palette.privateSheetTint), ("band", Palette.privateBandGlassTint),
                ] {
                    for page in pages {
                        var ground = over(components(tint, t).rgb, alpha: components(tint, t).alpha, page)
                        if surface != "sheet" {
                            let lift = components(surface == "glass" ? Palette.privateGlassLift : Palette.privateBandLift, t)
                            ground = over(lift.rgb, alpha: lift.alpha, ground)
                        }
                        for ((name, color), least) in zip([
                            ("glyph", Palette.privateGlyph), ("mark", Palette.privateAccent),
                            ("inactive title", Palette.privateInactiveTitle), ("dimmed", Palette.privateGlyphDimmed),
                        ], floors) {
                            let ink = components(color, t)
                            let ratio = contrast(over(ink.rgb, alpha: ink.alpha, ground), ground)
                            print("InkContrast coal \(surface) \(style == .dark ? "dark" : "light") \(level == .high ? "high" : "normal") page \(Int(page.r)) \(name): \(String(format: "%.2f", ratio))")
                            XCTAssertGreaterThanOrEqual(ratio, least, "\(name) on the \(surface), page \(page)")
                        }
                    }
                }
            }
        }
        let t = traits(.dark)
        XCTAssertGreaterThanOrEqual(contrast(components(Palette.privateSelectionInk, t).rgb, components(Palette.privateSelection, t).rgb), 10)
    }

    /// Private takes Coal's ink; outside it stays Lagoon.
    func testTheAccentFollowsThePrivateLook() {
        // Outside a window the trait stays set after its override goes away.
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        let view = UIView(), child = UIView()
        window.addSubview(view)
        view.addSubview(child)
        window.isHidden = false
        defer { window.isHidden = true }
        XCTAssertEqual(components(Palette.accent, view.traitCollection).rgb.b, 255, accuracy: 1)
        view.setPrivateLook(true)
        view.updateTraitsIfNeeded()
        child.updateTraitsIfNeeded()
        let t = child.traitCollection
        XCTAssertEqual(t.userInterfaceStyle, .dark)
        for color in [
            Palette.accent, Palette.accentOnGlass, Palette.accentOnPaper, Palette.pressed, Palette.surface, Palette.paperCard, Palette.onAccent,
            Palette.onAccentOnPaper, Palette.ink, Palette.inkSecondary, Palette.inkDisabled, Palette.placeholderInk, Palette.paperHairline,
            Palette.sheetGrabber, Palette.tabPlateEdge, Palette.cardEdge, Palette.iconTileEdge, Palette.iconLetterFill, Palette.iconTileForDarkMark,
            Palette.sheetScrim, Palette.drawerScrim,
        ] {
            assertNeutral(components(color, t).rgb)
        }
        XCTAssertGreaterThanOrEqual(contrast(components(Palette.onAccent, t).rgb, components(Palette.accent, t).rgb), 10)
        for ink in [Palette.accentOnPaper, Palette.ink, Palette.inkSecondary] {
            let ground = components(Palette.paperCard, t).rgb, c = components(ink, t)
            XCTAssertGreaterThanOrEqual(contrast(over(c.rgb, alpha: c.alpha, ground), ground), 4.5)
        }
        view.setPrivateLook(false)
        view.updateTraitsIfNeeded()
        XCTAssertFalse(view.traitCollection[PrivateLook.self])
        child.updateTraitsIfNeeded()
        XCTAssertEqual(components(Palette.accent, child.traitCollection).rgb.b, 255, accuracy: 1, "the regular blue is back")
    }

    /// Also when the glass gets its width after them.
    func testPrivatesEdgeFollowsTheGlass() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 200))
        let host = UIViewController()
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        let glass = Glass.makeView()
        glass.translatesAutoresizingMaskIntoConstraints = false
        host.view.addSubview(glass)
        let width = glass.widthAnchor.constraint(equalToConstant: 180)
        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: host.view.leadingAnchor), glass.topAnchor.constraint(equalTo: host.view.topAnchor),
            glass.heightAnchor.constraint(equalToConstant: 48), width,
        ])
        Glass.setPrivateEdge(true, on: glass)
        let edge = try XCTUnwrap(glass.contentView.subviews.first as? GlassEdge)
        for points in [180.0, 240, 120] {
            width.constant = points
            window.layoutIfNeeded()
            XCTAssertEqual(edge.frame, CGRect(x: 0, y: 0, width: points, height: 48))
        }
        Glass.setPrivateEdge(false, on: glass)
        XCTAssertTrue(edge.isHidden)

        let placed = Glass.makeView()
        host.view.addSubview(placed)
        Glass.setPrivateEdge(true, on: placed, framed: true)
        let line = try XCTUnwrap(placed.contentView.subviews.first as? GlassEdge)
        for points in [180.0, 240, 120] {
            placed.frame = CGRect(x: 0, y: 60, width: points, height: 48)
            window.layoutIfNeeded()
            XCTAssertEqual(line.frame, CGRect(x: 0, y: 0, width: points, height: 48))
        }
    }

    private func assertNeutral(_ c: RGB, line: UInt = #line) {
        XCTAssertEqual(c.r, c.g, accuracy: 0.5, "\(c)", line: line)
        XCTAssertEqual(c.g, c.b, accuracy: 0.5, "\(c)", line: line)
    }

    /// No channel leads in any color.
    func testEverythingPrivateIsNeutral() {
        let colors = [
            Palette.privateGlassTint, Palette.privateGlassTintOnPaper, Palette.privateBandGlassTint, Palette.privateBarGround, Palette.privateBackground,
            Palette.privateSheetTint, Palette.privateTabPlate, Palette.privateGlow, Palette.privateAccent,
            Palette.privateSelection, Palette.privateSelectionInk, Palette.privatePullFill, Palette.privatePullRest,
        ] + Palette.privateFocusRim + Palette.privateProgress + Palette.privatePullCycle + Palette.coalUnderside
            + [Palette.coalLifted, Palette.coalRaised, Palette.coalPaper]
        for style in [UIUserInterfaceStyle.light, .dark] {
            for color in colors {
                assertNeutral(components(color, traits(style)).rgb)
            }
        }
    }

    /// A deeper step cannot be seen on black, so what stands on the ground is lifted from it.
    func testWhatStandsOnCoalIsLifted() {
        let t = traits(.dark)
        let steps = [Palette.coal, Palette.coalRaised, Palette.coalLifted].map { components($0, t).rgb.r }
        XCTAssertEqual(steps, steps.sorted())
        XCTAssertGreaterThanOrEqual(steps[1] - steps[0], 12)
        XCTAssertGreaterThanOrEqual(steps[2] - steps[1], 9)
        let high = UITraitCollection { $0.userInterfaceStyle = .dark; $0.accessibilityContrast = .high; $0[PrivateLook.self] = true }
        XCTAssertGreaterThan(components(Palette.paperCard, high).rgb.r, steps[2])
    }
}
#endif
