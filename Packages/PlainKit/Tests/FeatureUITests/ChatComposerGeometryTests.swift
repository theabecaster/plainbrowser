#if os(iOS)
import Testing
import UIKit
@testable import FeatureUI

/// Concentric geometry of `ChatComposerView`'s field and Send button
/// (docs/decisions.md, "Composer: Send concentric with the field").
@MainActor
@Suite(.serialized) struct ChatComposerGeometryTests {
    private func makeComposer(category: UIContentSizeCategory = .large) -> (ChatComposerView, UIWindow) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 300))
        window.traitOverrides.preferredContentSizeCategory = category
        let composer = ChatComposerView()
        composer.translatesAutoresizingMaskIntoConstraints = false
        window.addSubview(composer)
        NSLayoutConstraint.activate([
            composer.leadingAnchor.constraint(equalTo: window.leadingAnchor),
            composer.trailingAnchor.constraint(equalTo: window.trailingAnchor),
            composer.bottomAnchor.constraint(equalTo: window.bottomAnchor),
        ])
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        // A second pass applies any height update `fitText()` made during `layoutSubviews()`.
        window.layoutIfNeeded()
        return (composer, window)
    }

    private func expectedTop(for font: UIFont) -> CGFloat {
        max(
            ChatComposerView.textVerticalInset,
            floor((ChatComposerView.fieldMinHeight - ceil(font.lineHeight)) / 2 - 0.5) + 0.5
        )
    }

    @Test func emptyFieldAndSendAreConcentric() throws {
        let (composer, window) = makeComposer()
        defer { window.isHidden = true }

        let field = composer.field
        let send = composer.sendButton
        let expectedInset = ChatComposerView.sendInset

        #expect(abs(field.bounds.height - 40) < 0.01, "one-line field is 40 pt tall")
        #expect(field.layer.cornerRadius == 20, "outer radius = Send radius (15) + inset (5)")
        #expect(field.layer.cornerCurve == .circular, "circular arc to stay concentric with Send")
        #expect(abs(composer.attachSlot.bounds.height - 40) < 0.01, "attach slot matches one-line field")

        // When empty, Send is scaled down while hidden; check its unscaled layout frame in `field`.
        let restingSend = CGRect(
            x: send.center.x - send.bounds.width / 2,
            y: send.center.y - send.bounds.height / 2,
            width: send.bounds.width,
            height: send.bounds.height
        )
        #expect(abs(restingSend.width - 30) < 0.01)
        #expect(abs(restingSend.height - 30) < 0.01)
        #expect(abs(restingSend.minY - expectedInset) < 0.01, "top inset is 5 pt")
        #expect(abs((field.bounds.maxY - restingSend.maxY) - expectedInset) < 0.01, "bottom inset is 5 pt")
        #expect(abs((field.bounds.maxX - restingSend.maxX) - expectedInset) < 0.01, "trailing inset is 5 pt")

        // Single-line text and placeholder share the same centred vertical inset.
        let font = try #require(composer.textView.font)
        #expect(composer.textView.textContainerInset.top == expectedTop(for: font))
        #expect(composer.textView.textContainerInset.bottom >= 0)
        let scale = window.screen.scale
        let onePixel = scale > 0 ? 1 / scale : 1.0 / 3
        #expect(abs(composer.placeholder.frame.minY - (composer.textView.frame.minY + composer.textView.textContainerInset.top)) < onePixel + 0.001)

        // Visible Send on a single line (identity transform) has the exact same 5 pt insets.
        composer.text = "Hello"
        window.layoutIfNeeded()
        window.layoutIfNeeded()
        #expect(abs(field.bounds.height - 40) < 0.01)
        #expect(send.transform == .identity)
        #expect(abs(send.frame.minY - expectedInset) < 0.01)
        #expect(abs((field.bounds.maxY - send.frame.maxY) - expectedInset) < 0.01)
        #expect(abs((field.bounds.maxX - send.frame.maxX) - expectedInset) < 0.01)
    }

    @Test func multiLineFieldKeepsBottomTrailingCornerConcentric() {
        let (composer, window) = makeComposer()
        defer { window.isHidden = true }

        composer.text = "First line\nSecond line"
        window.layoutIfNeeded()
        window.layoutIfNeeded()

        let field = composer.field
        let send = composer.sendButton
        let expectedInset = ChatComposerView.sendInset

        #expect(field.bounds.height > 40, "second line grows the field")
        #expect(field.layer.cornerRadius == 20)
        #expect(field.layer.cornerCurve == .circular)
        #expect(abs((field.bounds.maxY - send.frame.maxY) - expectedInset) < 0.01, "bottom inset stays 5 pt")
        #expect(abs((field.bounds.maxX - send.frame.maxX) - expectedInset) < 0.01, "trailing inset stays 5 pt")
    }

    @Test func extraSmallEmptyFieldCentersTextAndPlaceholder() throws {
        let (composer, window) = makeComposer(category: .extraSmall)
        defer { window.isHidden = true }

        #expect(abs(composer.field.bounds.height - 40) < 0.01, "one-line field is 40 pt tall")
        let font = try #require(composer.textView.font)
        #expect(composer.textView.textContainerInset.top == expectedTop(for: font))
        #expect(composer.textView.textContainerInset.bottom >= 0)
        #expect(composer.textView.textContainerInset.top > ChatComposerView.textVerticalInset)
        let scale = window.screen.scale
        let onePixel = scale > 0 ? 1 / scale : 1.0 / 3
        #expect(abs(composer.placeholder.frame.minY - (composer.textView.frame.minY + composer.textView.textContainerInset.top)) < onePixel + 0.001)

        let fontBefore = font.pointSize
        let singleLineTop = composer.textView.textContainerInset.top
        composer.text = "First line\nSecond line"
        window.layoutIfNeeded()
        window.layoutIfNeeded()

        #expect(composer.textView.font?.pointSize == fontBefore)
        #expect(composer.field.bounds.height > 40, "second line grows the field")
        #expect(composer.textView.textContainerInset.top == singleLineTop, "first line does not move when a second line appears")
    }

    @Test func singleLineEmojiKeepsFieldAtOneLineHeight() {
        let (composer, window) = makeComposer(category: .large)
        defer { window.isHidden = true }

        composer.text = "🙂"
        window.layoutIfNeeded()
        window.layoutIfNeeded()

        #expect(abs(composer.field.bounds.height - 40) < 0.01, "one-line emoji field stays 40 pt tall")
    }
}
#endif
