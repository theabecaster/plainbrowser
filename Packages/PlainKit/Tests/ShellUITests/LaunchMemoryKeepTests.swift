#if canImport(UIKit)
import BrowserCore
import Foundation
@testable import ShellUI
import Testing
import UIKit

/// A leave while the remembered picture still stands for an unpainted page keeps that picture
/// (fix-relaunch-white): the hint and its file stay, only the time away moves on.
@MainActor @Suite struct LaunchMemoryKeepTests {
    @Test func keepingMovesOnlyTheTimeAway() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "launch-keep-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let defaults = try #require(UserDefaults(suiteName: "launch-keep-\(UUID().uuidString)"))
        let window = UUID()
        let memory = LaunchMemory(directory: directory, defaults: defaults, windowID: window)
        let first = Date(timeIntervalSince1970: 1_000)
        let hint = LaunchHint(tabID: UUID(), windowID: window, url: URL(string: "https://example.com/a")!, leftAt: first)
        let picture = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        memory.save(hint, picture: picture, generation: memory.beginSave())
        await memory.waitForWrites()
        let saved = try #require(memory.hint)
        #expect(!saved.picture.isEmpty)

        let later = Date(timeIntervalSince1970: 2_000)
        memory.keep(leftAt: Date(timeIntervalSince1970: 1_500), generation: memory.beginSave() - 1)
        #expect(memory.hint?.leftAt == saved.leftAt, "a keep from before a newer save does nothing")
        memory.keep(leftAt: later, generation: memory.beginSave())
        let kept = try #require(memory.hint)
        #expect(kept.picture == saved.picture, "the same picture")
        #expect(kept.url == saved.url && kept.tabID == saved.tabID)
        #expect(kept.leftAt == later, "only the time away moves on")
        #expect(FileManager.default.fileExists(atPath: directory.appending(path: kept.picture).path(percentEncoded: false)))
    }
}
#endif
