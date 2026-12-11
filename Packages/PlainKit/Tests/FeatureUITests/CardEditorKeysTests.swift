#if os(iOS)
import Foundation
import Storage
import SwiftUI
import Testing
import UIKit
@testable import FeatureUI

/// The card editor's shaped fields keep every key (AutoFillTests: "03/9" for "03/29" on a loaded
/// test Mac, 2026-12-10). The expiry gains its slash and the number its spaces while the keys keep
/// coming; whatever the gap between two keys, the field ends with every digit typed, in order.
/// The keys go in as the keyboard puts them in (`insertText` on the focused field), with the main
/// thread free between them for exactly the gap, so the editor's own updates land where they fall.
@MainActor
@Suite(.serialized) struct CardEditorKeysTests {
    /// Gaps between two keys: none (all at once), one turn of the main thread, then milliseconds
    /// from a fast typist's to a slow one's.
    nonisolated static let gaps: [Int] = [-1, 0, 1, 2, 5, 10, 20, 50, 100, 150, 250]

    @Test(arguments: gaps) func theExpiryKeepsEveryKey(gap: Int) async throws {
        let (window, field) = try await editorField(.creditCardExpiration)
        defer { window.isHidden = true }
        try await type("0329", into: field, gap: gap)
        let text = await settled(field, to: "03/29")
        report("expiry, gap \(gap) ms: \(text)")
        #expect(text == "03/29", "gap \(gap) ms: \"\(text)\"")
    }

    @Test(arguments: gaps) func theNumberKeepsEveryKey(gap: Int) async throws {
        let (window, field) = try await editorField(.creditCardNumber)
        defer { window.isHidden = true }
        try await type("4242424242424242", into: field, gap: gap)
        let text = await settled(field, to: "4242 4242 4242 4242")
        report("number, gap \(gap) ms: \(text)")
        #expect(text == "4242 4242 4242 4242", "gap \(gap) ms: \"\(text)\"")
    }

    // MARK: Helpers

    /// A new card's editor on screen, and its field for `content` (the number or the expiry),
    /// focused.
    private func editorField(_ content: UITextContentType) async throws -> (UIWindow, UIView & UIKeyInput) {
        let model = AutoFillSettingsModel(store: InMemoryAutoFillStore())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: AutoFillAddCardSheet(model: model, startsScanning: false) { _ in })
        window.makeKeyAndVisible()
        // The editor focuses the number on appearing; that comes first, so it can't take the focus
        // back from the field under test.
        var opening: (UIView & UIKeyInput)?
        var found: (UIView & UIKeyInput)?
        for _ in 0..<300 where opening?.isFirstResponder != true || found == nil {
            opening = Self.fields(in: window).first { $0.content == .creditCardNumber }?.field
            found = Self.fields(in: window).first { $0.content == content }?.field
            // A turn of the main thread for SwiftUI to build the list (a poll's interval).
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(opening?.isFirstResponder == true, "the editor opens on the number")
        let field = try #require(found, "the editor's field")
        _ = field.becomeFirstResponder()
        for _ in 0..<200 where !field.isFirstResponder {
            // A poll's interval while the field takes the focus.
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(field.isFirstResponder)
        return (window, field)
    }

    private static func fields(in view: UIView) -> [(field: UIView & UIKeyInput, content: UITextContentType?)] {
        var found: [(field: UIView & UIKeyInput, content: UITextContentType?)] = []
        if let field = view as? UITextField { found.append((field, field.textContentType)) }
        if let field = view as? UITextView { found.append((field, field.textContentType)) }
        for sub in view.subviews { found += fields(in: sub) }
        return found
    }

    /// `keys` one at a time; between two, `gap` ms with the main thread free (0: one turn of it,
    /// -1: none, every key at once).
    private func type(_ keys: String, into field: UIKeyInput, gap: Int) async throws {
        for (index, key) in keys.enumerated() {
            if index > 0 {
                // The gap between two keys is what the test is about: the time the editor's own
                // updates get between them.
                if gap > 0 { try await Task.sleep(for: .milliseconds(gap)) } else if gap == 0 { await Task.yield() }
            }
            field.insertText(String(key))
        }
    }

    /// The field's text once it reads `expected`, or what it reads after 3 s without it (a guard
    /// against a lost key, never a measurement: the right text returns at once).
    private func settled(_ field: UIView, to expected: String) async -> String {
        let read = { (field as? UITextField)?.text ?? (field as? UITextView)?.text ?? "" }
        let deadline = ContinuousClock.now + .seconds(3)
        while read() != expected, ContinuousClock.now < deadline {
            // A poll's interval.
            try? await Task.sleep(for: .milliseconds(20))
        }
        return read()
    }

    private func report(_ line: String) {
        print("[plain-measure] \(line)")
    }
}
#endif
