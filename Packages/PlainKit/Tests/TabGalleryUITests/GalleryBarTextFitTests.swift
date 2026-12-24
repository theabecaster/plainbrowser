#if canImport(UIKit)
import DesignSystem
@testable import TabGalleryUI
import Testing
import UIKit

/// The switcher's bar: every control has one place, whichever others show, at every text size, and
/// nothing is cut or touches (351 pt of room on the narrowest phone, 296 on one zoomed to 320).
@MainActor
struct GalleryBarTextFitTests {
    /// What the bar shows: the usual; the other side, with tabs; an empty private side; two
    /// profiles and one tab; no tabs open.
    private static let states: [(menu: Bool, newTab: Bool, done: Bool)] = [
        (true, true, true), (true, true, false), (false, false, false), (false, true, true), (true, false, true),
    ]

    @Test(arguments: [CGFloat(296), 351, 366, 378, 600], [false, true])
    func everyControlKeepsItsPlace(width: CGFloat, spanish: Bool) throws {
        for category: UIContentSizeCategory in [.large, .extraExtraExtraLarge, .accessibilityExtraExtraExtraLarge] {
            try Self.withBar(category: category, spanish: spanish) { bar in
                var places: [String: CGRect] = [:]
                for state in Self.states {
                    // One digit, two, and none: a count moves nothing either.
                    for counts in [(5, 2), (48, 12), (1, 0)] {
                        bar.setMode(isPrivate: counts.0 == 48, regularCount: counts.0, privateCount: counts.1)
                        Self.show(bar, state, width: width)
                        #expect(bar.bounds.width <= width)
                        #expect(bar.menuButton.isHidden != state.menu && bar.newTabButton.isHidden != state.newTab)
                        #expect(bar.doneButton.isHidden != state.done)
                        for (name, view) in Self.controls(bar) where !view.isHidden {
                            let frame = view.convert(view.bounds, to: bar)
                            #expect(places[name, default: frame] == frame, "\(name) moved in \(state) at \(category.rawValue)")
                            places[name] = frame
                        }
                    }
                }
                let menu = try #require(places["More"]), toggle = try #require(places["switch"])
                let newTab = try #require(places["New Tab"]), done = try #require(places["Done"])
                for target in [menu, newTab, done] { #expect(target.size == CGSize(width: 44, height: 44)) }
                #expect(menu.minX == bar.bounds.maxX - done.maxX, "both ends alike")
                // 8 pt of space between two pieces, and each piece's own 4 round its controls.
                let apart = Spacing.s + Spacing.xs * 2 - 0.01
                #expect(toggle.minX - menu.maxX >= apart && newTab.minX - toggle.maxX >= apart, "\(width) pt, \(category.rawValue)")
                #expect(newTab.maxX <= done.minX)
                let plus = try #require(bar.newTabButton.imageView), check = try #require(bar.doneButton.imageView)
                Self.show(bar, Self.states[0], width: width)
                bar.layoutIfNeeded()
                let between = check.convert(check.bounds, to: bar).minX - plus.convert(plus.bounds, to: bar).maxX
                // No larger than the page's bar draws its own.
                let largest = UIImage.SymbolConfiguration(pointSize: 21, weight: .semibold, scale: .large)
                for (view, name) in [(plus, "plus"), (check, "checkmark")] {
                    let limit = try #require(UIImage(systemName: name, withConfiguration: largest)).size.width + 0.5
                    #expect(view.bounds.width <= limit, "\(name) \(view.bounds.width) pt, at most \(limit), at \(category.rawValue)")
                }
                #expect(between >= Spacing.s, "\(between) pt between the two glyphs at \(category.rawValue)")
                if bar.form.isCentered { #expect(abs(toggle.midX - bar.bounds.midX) < 0.01) }
                for side in [bar.modeSwitch.privateSide, bar.modeSwitch.tabsSide] {
                    let words = try #require(side.attributedTitle(for: .normal)).size().width
                    #expect(words <= side.bounds.width, "\(words) pt of words in \(side.bounds.width)")
                }
            }
        }
    }

    /// An iPhone 17 at the usual text size keeps the counts; a narrow one drops them and nothing
    /// else, with the switch on the middle.
    @Test func theCountsGoFirst() throws {
        try Self.withBar { bar in
            _ = bar.fit(width: 378)
            #expect(bar.form == .counts && bar.modeSwitch.showsCounts)
            _ = bar.fit(width: 351)
            #expect(bar.form == .plain && !bar.modeSwitch.showsCounts)
            _ = bar.fit(width: 600)
            #expect(bar.form == .counts && bar.modeSwitch.showsCounts, "with room again they come back")
        }
    }

    /// Done is a check mark, and still "Done" to VoiceOver and on a long press.
    @Test func doneKeepsItsName() throws {
        try Self.withBar { bar in
            #expect(bar.doneButton.accessibilityLabel == "Done" && bar.doneButton.accessibilityIdentifier == "galleryDone")
            #expect(bar.doneButton.showsLargeContentViewer && bar.doneButton.largeContentTitle == "Done")
            #expect(bar.doneButton.image(for: .normal) != nil && bar.doneButton.title(for: .normal) == nil)
        }
    }

    /// Animated, a control arrives at its place: nothing slides, the ones that stay least of all.
    @Test func aControlComesAndGoesInPlace() async throws {
        try await Self.withBar { bar in
            Self.show(bar, Self.states[0], width: 378)
            let toggle = bar.modeSwitch.convert(bar.modeSwitch.bounds, to: bar)
            let done = bar.doneButton.convert(bar.doneButton.bounds, to: bar)
            for state in [Self.states[2], Self.states[0]] {
                bar.setShown(menu: state.menu, newTab: state.newTab, done: state.done)
                bar.animateRowChange(animated: true, canAnimate: { true }) { bar.superview?.layoutIfNeeded() }
                #expect(bar.modeSwitch.convert(bar.modeSwitch.bounds, to: bar) == toggle)
                for _ in 0..<300 where bar.doneButton.isHidden == state.done || bar.doneButton.alpha < 1 {
                    // The interval of a bounded poll: the change has no end to await.
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(bar.doneButton.isHidden != state.done && bar.doneButton.alpha == 1)
                #expect(bar.modeSwitch.convert(bar.modeSwitch.bounds, to: bar) == toggle)
            }
            #expect(bar.doneButton.convert(bar.doneButton.bounds, to: bar) == done)
        }
    }

    /// The trailing glass is as wide as the buttons it holds, and fades out at the width it had.
    @Test func theTrailingGlassLeavesAsWideAsItWas() throws {
        try Self.withBar { bar in
            var widths: [CGFloat] = []
            for state in [(true, true, true), (true, true, false), (false, false, false), (true, false, true), (false, false, false)] {
                Self.show(bar, state, width: 378)
                widths.append(bar.trailingFrame.width)
            }
            #expect(widths == [96, 52, 52, 52, 52])
            #expect(bar.trailingFrame.maxX == bar.bounds.maxX, "it stays round the place Done had")
        }
    }

    // MARK: Host

    private static func controls(_ bar: GalleryBottomBar) -> [(String, UIView)] {
        [("More", bar.menuButton), ("switch", bar.modeSwitch), ("New Tab", bar.newTabButton), ("Done", bar.doneButton)]
    }

    private static func show(_ bar: GalleryBottomBar, _ state: (menu: Bool, newTab: Bool, done: Bool), width: CGFloat) {
        bar.setShown(menu: state.menu, newTab: state.newTab, done: state.done)
        bar.frame = CGRect(origin: .zero, size: bar.fit(width: width))
        bar.animateRowChange(animated: false, canAnimate: { false }) { bar.layoutIfNeeded() }
    }

    private static func withBar(
        category: UIContentSizeCategory = .large, spanish: Bool = false, _ body: (GalleryBottomBar) async throws -> Void
    ) async throws {
        let window = window(category)
        defer { window.isHidden = true }
        try await body(bar(in: window, spanish: spanish))
    }

    private static func withBar(
        category: UIContentSizeCategory = .large, spanish: Bool = false, _ body: (GalleryBottomBar) throws -> Void
    ) throws {
        let window = window(category)
        defer { window.isHidden = true }
        try body(bar(in: window, spanish: spanish))
    }

    private static func window(_ category: UIContentSizeCategory) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 700, height: 800))
        window.traitOverrides.preferredContentSizeCategory = category
        window.isHidden = false
        return window
    }

    private static func bar(in window: UIWindow, spanish: Bool) -> GalleryBottomBar {
        let bar = GalleryBottomBar()
        if spanish { bar.modeSwitch.words = ("Privadas", "Pestañas") }
        bar.showsPrivateButton = true
        window.addSubview(bar)
        window.layoutIfNeeded()
        return bar
    }
}
#endif
