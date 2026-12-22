#if canImport(UIKit)
import BrowserCore
import DesignSystem
import FeatureUI
@testable import ShellUI
import Testing
import UIKit

/// The default-browser ask's row in the search field: its close button is whole and full size, and
/// the row keeps its height when it says Plain is the default, so nothing under it moves.
@MainActor
struct DefaultAskRowTests {
    private func row(_ item: SheetItem, width: CGFloat, text: UIContentSizeCategory = .large) -> (UIWindow, SuggestionRow) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width + 40, height: 600))
        window.traitOverrides.preferredContentSizeCategory = text
        window.isHidden = false
        let row = SuggestionRow()
        row.translatesAutoresizingMaskIntoConstraints = false
        window.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: window.leadingAnchor, constant: 20),
            row.widthAnchor.constraint(equalToConstant: width),
            row.topAnchor.constraint(equalTo: window.topAnchor, constant: 40),
        ])
        row.configure(item, index: 0)
        window.layoutIfNeeded()
        return (window, row)
    }

    private func close(in row: SuggestionRow) -> UIButton? {
        row.pasteSlot.subviews.compactMap { $0 as? UIButton }.first { !$0.isHidden }
    }

    @Test(arguments: [CGFloat(343), 358, 402, 700])
    func theCloseButtonIsFullSizeBesideTheWords(width: CGFloat) throws {
        let (window, row) = row(.defaultBrowser(done: false), width: width)
        defer { window.isHidden = true }
        let button = try #require(close(in: row))
        let frame = button.convert(button.bounds, to: row)
        #expect(frame.width >= Metrics.tapTarget && frame.height >= Metrics.tapTarget)
        #expect(row.bounds.contains(frame))
        #expect(try #require(row.textColumn).frame.maxX <= frame.minX)
        #expect(row.hitTest(CGPoint(x: frame.midX, y: frame.midY), with: nil) === button)
        #expect(row.accessibilityElements?.count == 2, "the ask and its close button")
        var closed = false
        row.onClose = { closed = true }
        button.sendActions(for: .primaryActionTriggered)
        #expect(closed)
    }

    @Test(arguments: [CGFloat(300), 343, 358, 402, 440, 700], [UIContentSizeCategory.small, .large, .extraExtraExtraLarge, .accessibilityExtraExtraExtraLarge])
    func theDoneRowKeepsTheHeight(width: CGFloat, text: UIContentSizeCategory) {
        let (first, asking) = row(.defaultBrowser(done: false), width: width, text: text)
        let (second, done) = row(.defaultBrowser(done: true), width: width, text: text)
        defer { first.isHidden = true; second.isHidden = true }
        #expect(abs(asking.bounds.height - done.bounds.height) < 0.5, "\(asking.bounds.height) then \(done.bounds.height)")
        #expect(close(in: done) == nil)
        #expect(!done.isEnabled && done.pick == nil)
    }

    /// Rows are reused: a page after the ask gets its one line, whole width and no close button.
    @Test func aReusedRowKeepsNothingOfTheAsk() {
        let (window, row) = row(.defaultBrowser(done: false), width: 358)
        defer { window.isHidden = true }
        row.configure(.recent(url: URL(string: "https://example.com/a")!, title: "A"), index: 0)
        window.layoutIfNeeded()
        #expect(close(in: row) == nil && row.pasteSlot.frame.width == 0)
        #expect(row.bounds.height == Metrics.rowHeight)
        #expect(row.accessibilityIdentifier == "suggestion.page.0")
    }
}
#endif
