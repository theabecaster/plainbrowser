#if os(iOS)
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import FeatureUI

/// The card's light, three options for the owner to choose from (owner, 2026-12-16: "the shine
/// looks like a rainbow"): one contact sheet each, from the real card view, every icon in light and
/// dark, at rest and tilted. Written to `PLAIN_SHEET_DIR` (`TEST_RUNNER_PLAIN_SHEET_DIR` through
/// xcodebuild), else the temporary folder; the path is printed as a `SHEET` line.
@Suite(.serialized) @MainActor struct PassportCardLightOptionsTests {
    private static let face = PassportCardFace(handle: "ivy", memberSince: "Member since December 2026", number: "No. 004213", stamp: 1)
    private static let tilts = [CGSize.zero, CGSize(width: 0.45, height: -0.3)]

    private struct Cell: View {
        var style: PassportCardLight.Style
        var icon: AppIconChoice
        var scheme: ColorScheme
        var tilt: CGSize

        var body: some View {
            PassportCardFront(face: PassportCardLightOptionsTests.face, width: 354, tilt: tilt, light: style, icon: icon)
                .padding(24)
                .background(scheme == .dark ? Color(red: 0.07, green: 0.09, blue: 0.16) : Color(red: 0.97, green: 0.94, blue: 0.88))
                .environment(\.colorScheme, scheme)
        }
    }

    private struct Sheet: View {
        var style: PassportCardLight.Style

        var body: some View {
            VStack(alignment: .leading, spacing: 0) {
                Text("Option \(style.rawValue): tilt 0 | tilt (0.45, -0.3)").font(.system(size: 22, weight: .semibold)).padding(16)
                ForEach(AppIconChoice.allCases, id: \.self) { icon in
                    ForEach([ColorScheme.light, .dark], id: \.self) { scheme in
                        HStack(spacing: 0) {
                            Text("\(icon.rawValue)\n\(scheme == .dark ? "dark" : "light")")
                                .font(.system(size: 15, weight: .medium)).frame(width: 90, alignment: .leading).padding(.leading, 12)
                            ForEach(0..<2, id: \.self) { i in
                                Cell(style: style, icon: icon, scheme: scheme, tilt: PassportCardLightOptionsTests.tilts[i])
                            }
                        }
                    }
                }
            }
            .background(Color.white)
        }
    }

    @Test(arguments: [PassportCardLight.Style.satin, .wash, .foil, .current])
    func contactSheet(_ style: PassportCardLight.Style) throws {
        let renderer = ImageRenderer(content: Sheet(style: style))
        renderer.scale = 2
        let image = try #require(renderer.uiImage, "no sheet")
        let data = try #require(image.pngData())
        let dir = ProcessInfo.processInfo.environment["PLAIN_SHEET_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appending(path: "passport-light-\(style.rawValue).png")
        try data.write(to: url)
        print("SHEET \(url.path)")
        #expect(image.size.width > 800)
    }
}
#endif
