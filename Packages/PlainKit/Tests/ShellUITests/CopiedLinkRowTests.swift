#if canImport(UIKit)
import BrowserCore
import DesignSystem
@testable import ShellUI
import Testing
import UIKit

/// The Open Copied Link row's Paste button is whole: never cut by its slot or the row's edge, never
/// under the text (owner, 2026-12-09, Duo outer screen: "a weird cut out piece of a circle ... all
/// the way in the right").
///
/// `UIPasteControl` reports no size when it is made (0 x 0, here and in the app); the system
/// gives it one once it has drawn its label (66 x 34 pt at the default text size in the
/// simulator). The row used to fix its slot's width at that first, empty size (8 pt) and clip it,
/// so only the capsule's right cap showed. Here the system's size is stood in for by constraints
/// on the button, set after the row is configured, as the system's arrives after it (the button
/// hugs its size just below required, so a stand-in width wins without a conflict).
@MainActor
struct CopiedLinkRowTests {
    private func row(width: CGFloat, url: URL? = nil) -> (UIWindow, SuggestionRow) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width + 40, height: 400))
        window.isHidden = false
        let row = SuggestionRow()
        row.translatesAutoresizingMaskIntoConstraints = false
        window.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: window.leadingAnchor, constant: 20),
            row.widthAnchor.constraint(equalToConstant: width),
            row.topAnchor.constraint(equalTo: window.topAnchor, constant: 80),
        ])
        row.configure(.copiedLink(url), index: 0)
        window.layoutIfNeeded()
        return (window, row)
    }

    /// The button's size as the system reports it: the default size, the largest non-accessibility
    /// size, and accessibility sizes (taller than the 52 pt row's room).
    static let systemSizes: [CGSize] = [
        CGSize(width: 66.3, height: 34.3), CGSize(width: 80, height: 40), CGSize(width: 110, height: 52),
        CGSize(width: 140, height: 68),
    ]

    @Test(arguments: [CGFloat(300), 343, 375, 418, 440])
    func pasteIsWholeInsideTheRow(width: CGFloat) throws {
        for size in Self.systemSizes {
            let (window, row) = row(width: width)
            let paste = try #require(row.shownPasteControl, "Paste shows for another app's link")
            NSLayoutConstraint.activate([
                paste.widthAnchor.constraint(equalToConstant: size.width),
                paste.heightAnchor.constraint(equalToConstant: size.height),
            ])
            window.layoutIfNeeded()
            let frame = paste.convert(paste.bounds, to: row)
            let slot = row.pasteSlot.frame
            let text = try #require(row.textColumn).frame
            let label = "\(width) pt row, Paste \(size)"
            #expect(abs(frame.width - size.width) < 0.5 && abs(frame.height - size.height) < 0.5, "\(label): full size, \(frame)")
            // Whole: inside its slot and inside the row, clear of its rounded corners' edge.
            #expect(slot.contains(frame), "\(label): cut by its slot \(slot), \(frame)")
            #expect(row.bounds.insetBy(dx: Spacing.xs, dy: Spacing.xs).contains(frame), "\(label): off the row \(row.bounds), \(frame)")
            #expect(text.maxX <= frame.minX, "\(label): the text \(text) runs under Paste \(frame)")
            window.isHidden = true
        }
    }

    @Test func aKnownLinkHasNoPasteAndAnEmptySlot() {
        let (window, row) = row(width: 343, url: URL(string: "https://example.com/a")!)
        #expect(row.shownPasteControl == nil)
        #expect(row.pasteSlot.frame.width == 0)
        window.isHidden = true
    }

    /// A row that showed Paste and then shows a page (rows are reused) gives the slot back, and
    /// takes the button whole again when it is the copied link's row once more.
    @Test func aReusedRowGivesTheSlotBackAndTakesItAgain() throws {
        let (window, row) = row(width: 343)
        let paste = try #require(row.shownPasteControl)
        paste.widthAnchor.constraint(equalToConstant: 66).isActive = true
        window.layoutIfNeeded()
        #expect(row.pasteSlot.frame.width == 66 + 2 * Spacing.xs)
        row.configure(.suggestion(.page(url: URL(string: "https://example.com/a")!, title: "A", isFavorite: false, isSaved: false)), index: 0)
        window.layoutIfNeeded()
        #expect(row.shownPasteControl == nil)
        #expect(row.pasteSlot.frame.width == 0)
        row.configure(.copiedLink(nil), index: 0)
        window.layoutIfNeeded()
        let again = try #require(row.shownPasteControl)
        #expect(again === paste, "one button per row, reused")
        #expect(row.pasteSlot.frame.width == 66 + 2 * Spacing.xs)
        #expect(row.pasteSlot.frame.contains(again.convert(again.bounds, to: row)))
        window.isHidden = true
    }
}
#endif
