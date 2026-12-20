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

    #if DEBUG
    /// M1 (bug audit): the launch hint is decoded once on the main thread, at the first frame;
    /// later reads (each leave's `keep`) and what this memory wrote itself never decode again.
    /// Bytes another window writes are still read.
    @Test func theHintIsDecodedOncePerValue() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "launch-decode-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "launch-decode-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let window = UUID()
        // The last launch's hint.
        let earlier = LaunchMemory(directory: directory, defaults: defaults, windowID: window)
        let hint = LaunchHint(tabID: UUID(), windowID: window, url: URL(string: "https://example.com/a")!, leftAt: Date(timeIntervalSince1970: 1_000))
        earlier.saveHintOnly(hint, generation: earlier.beginSave())

        let memory = LaunchMemory(directory: directory, defaults: defaults, windowID: window)
        #expect(memory.hint?.tabID == hint.tabID)
        #expect(memory.hint?.tabID == hint.tabID)
        #expect(memory.decodeCount == 1, "one decode for the first frame")
        memory.keep(leftAt: Date(timeIntervalSince1970: 2_000), generation: memory.beginSave())
        #expect(memory.hint?.leftAt == Date(timeIntervalSince1970: 2_000))
        #expect(memory.decodeCount == 1, "a leave reads what it wrote without decoding")

        // Another window leaves last: a window-less memory reads its new hint.
        let other = UUID()
        let elsewhere = LaunchMemory(directory: directory, defaults: defaults, windowID: other)
        let otherHint = LaunchHint(tabID: UUID(), windowID: other, url: URL(string: "https://example.com/b")!, leftAt: Date(timeIntervalSince1970: 3_000))
        let windowless = LaunchMemory(directory: directory, defaults: defaults, windowID: nil)
        #expect(windowless.hint?.tabID == hint.tabID)
        elsewhere.saveHintOnly(otherHint, generation: elsewhere.beginSave())
        #expect(windowless.hint?.tabID == otherHint.tabID)
    }
    #endif
}
#endif
