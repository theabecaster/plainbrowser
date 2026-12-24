#if os(iOS)
import PlainShared
import SwiftUI
import Testing
import UIKit
import WidgetKit
@testable import WidgetUI

@Suite struct WidgetTimelineTests {
    @Test func oneEntryWithTheFavoritesAndNoRefresh() {
        let favorites = SearchWidgetContent.sample.favorites
        let provider = SearchProvider { SearchWidgetContent(favorites: favorites + favorites) }
        let timeline = provider.timeline()
        #expect(timeline.entries.count == 1)
        #expect(timeline.entries.first?.content.favorites == favorites)
        #expect(timeline.policy == .never)
    }

    /// Bug audit W13: after a failed read the widget reads again in a quarter hour, instead of
    /// staying empty until the app next changes the favorites.
    @Test func aFailedReadIsRetried() {
        let now = Date(timeIntervalSince1970: 1_000)
        let failed = SearchProvider { SearchWidgetContent(favorites: [], readFailed: true) }
        #expect(failed.timeline(now: now).policy == .after(now.addingTimeInterval(SearchWidgetContent.retryAfterFailedRead)))
        let empty = SearchProvider { SearchWidgetContent(favorites: []) }
        #expect(empty.timeline(now: now).policy == .never)
    }

    @Test func theGalleryShowsTheSampleUntilThereAreFavorites() {
        let empty = SearchProvider { SearchWidgetContent(favorites: []) }
        #expect(empty.snapshot(isPreview: true).content == .sample)
        #expect(empty.snapshot(isPreview: false).content.favorites.isEmpty)
    }
}

/// Renders the widget faces to PNGs for review (docs/workflow.md, design review) into the folder
/// `PLAIN_WIDGET_SHOTS` (pass `TEST_RUNNER_PLAIN_WIDGET_SHOTS` to xcodebuild); the path is printed.
/// A tool, not a test: without the folder it doesn't run (and writes nothing).
@MainActor @Suite(.enabled(if: ProcessInfo.processInfo.environment["PLAIN_WIDGET_SHOTS"] != nil, "writes screenshots; set PLAIN_WIDGET_SHOTS to a folder"))
struct WidgetFaceRenders {
    private static let folder: URL = {
        let url = URL(filePath: ProcessInfo.processInfo.environment["PLAIN_WIDGET_SHOTS"] ?? "", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    /// A Home Screen widget's frame: paper behind, 16 pt margins, the system's corner radius.
    private func homeScreen(_ content: some View, size: CGSize) -> some View {
        ZStack {
            WidgetPaper()
            content.padding(16)
        }
        .frame(width: size.width, height: size.height)
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .padding(20)
        .background(Color(white: 0.55))
    }

    /// A stand-in site icon: a rounded square with a white mark, 96 px as icons are stored.
    private static func icon(_ color: UIColor) -> Data {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 96, height: 96), format: {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            return format
        }())
        return renderer.pngData { context in
            color.setFill()
            UIBezierPath(roundedRect: CGRect(x: 0, y: 0, width: 96, height: 96), cornerRadius: 20).fill()
            UIColor.white.setFill()
            UIBezierPath(ovalIn: CGRect(x: 28, y: 28, width: 40, height: 40)).fill()
        }
    }

    private func render(_ view: some View, name: String, dark: Bool) throws {
        let renderer = ImageRenderer(content: view.environment(\.colorScheme, dark ? .dark : .light))
        renderer.scale = 3
        let image = try #require(renderer.uiImage)
        let url = Self.folder.appending(path: "\(name)-\(dark ? "dark" : "light").png")
        try #require(image.pngData()).write(to: url)
        print("[plain-widget-shot] \(url.path)")
    }

    @Test(arguments: [false, true]) func faces(dark: Bool) throws {
        let small = CGSize(width: 170, height: 170)
        let medium = CGSize(width: 364, height: 170)
        try render(homeScreen(SmallSearch(), size: small), name: "small", dark: dark)
        try render(homeScreen(MediumSearch(favorites: SearchWidgetContent.sample.favorites), size: medium),
                   name: "medium", dark: dark)
        try render(homeScreen(MediumSearch(favorites: Array(SearchWidgetContent.sample.favorites.prefix(2))), size: medium),
                   name: "medium-two", dark: dark)
        try render(homeScreen(MediumSearch(favorites: []), size: medium), name: "medium-empty", dark: dark)
        // Site icons for three of the four (the fourth never had one: its monogram).
        let favorites = SearchWidgetContent.sample.favorites
        let colors: [UIColor] = [.systemOrange, .black, .systemPurple]
        var icons: [String: Data] = [:]
        for (favorite, color) in zip(favorites, colors) { icons[favorite.id] = Self.icon(color) }
        try render(homeScreen(MediumSearch(favorites: favorites, icons: icons), size: medium), name: "medium-icons", dark: dark)
        let lock = ZStack { Color.black; HStack(spacing: 24) {
            AccessoryCircular().frame(width: 72, height: 72)
            AccessoryRectangular().frame(width: 172, height: 76)
        } }
        .frame(width: 320, height: 120)
        .environment(\.colorScheme, .dark)
        .foregroundStyle(.white)
        try render(lock, name: "lockscreen", dark: dark)
    }
}
#endif
