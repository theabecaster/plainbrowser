#if os(iOS)
import BrowserCore
import DesignSystem
import Foundation
@testable import ShellUI
import Storage
import Testing
import UIKit
import WebEngine

/// The top bar beside a status corner (the Duo's inner screen): Back and Forward, then Messages and
/// Tabs by the pill, the pill in the middle of the page, then New Tab and More
/// (docs/research/duo-bar-composition.md). Without a corner (iPad) and on a phone the row is as it was.
@MainActor
@Suite(.serialized)
struct TopBarPairsTests {
    nonisolated static let landscape = CGSize(width: 951, height: 669)
    nonisolated static let portrait = CGSize(width: 669, height: 951)
    /// The status items' corner as the device reports it, at the right in every layout direction.
    static func corner(_ size: CGSize) -> CGRect { CGRect(x: size.width - 124, y: 26, width: 124, height: 44) }

    @Test(arguments: [landscape, portrait])
    func evenPairsAroundAPillInTheMiddle(_ size: CGSize) throws {
        let (browser, window) = try Self.host(size, corner: Self.corner(size))
        defer { Self.tearDown(browser, in: window) }
        let x = Self.frames(browser)
        let pill = Self.frame(browser.pill)
        #expect(abs(pill.midX - size.width / 2) <= 0.5, "pill \(pill)")
        #expect(abs(pill.width - (size.width - 452)) <= 0.5, "226 pt each side: \(pill)")
        let order: [PageButton] = [.back, .forward, .messages, .tabs, .newTab, .more]
        for (a, b) in zip(order, order.dropFirst()) { #expect(x[a]!.maxX <= x[b]!.minX + 0.5, "\(a) before \(b)") }
        #expect(abs(x[.back]!.minX - 12) <= 0.5)
        #expect(abs(x[.messages]!.minX - x[.forward]!.maxX - 20) <= 0.5, "a gap between Forward and Messages")
        #expect(abs(x[.tabs]!.minX - x[.messages]!.maxX - 12) <= 0.5, "a smaller one inside the pair")
        #expect(abs(pill.minX - x[.tabs]!.maxX - 6) <= 0.5)
        #expect(abs(x[.newTab]!.minX - pill.maxX - 6) <= 0.5)
        #expect(abs(x[.more]!.maxX - (size.width - 132)) <= 0.5, "More where it was, before the clock")
        for frame in x.values { #expect(abs(frame.width - 44) <= 0.5 && abs(frame.height - 44) <= 0.5) }
        // Their ends pass touches on, and VoiceOver reads the row as the eye does.
        let point = CGPoint(x: x[.tabs]!.midX, y: x[.tabs]!.midY)
        let bar = browser.buttonBar
        #expect(!browser.isEditingAddress && bar.alpha == 1, "at rest: the bar's alpha is \(bar.alpha)")
        #expect(
            bar.hitTest(browser.view.convert(point, to: bar), with: nil) === bar.button(.tabs),
            "\(point) in \(bar.frame), pair \(bar.pairGroup.frame), touches \(bar.isUserInteractionEnabled)"
        )
        let row = try #require(browser.pill.superview as? ChromeRowView)
        let read = (row.accessibilityElements ?? []).map { ($0 as? UIView)?.accessibilityIdentifier ?? "" }
        #expect(read.filter { !$0.isEmpty && $0 != "addressPill" }.prefix(4) == ["back", "forward", "bar.messages", "tabs"])
        #expect(row.accessibilityElements?.firstIndex { ($0 as? UIView) === browser.pill } == 4)
        #expect(read.suffix(2) == ["newTab", "more"])
    }

    /// Nothing in the row moves as buttons come and go, the tab turns private or the field opens.
    @Test(arguments: [landscape, portrait])
    func onePlace(_ size: CGSize) throws {
        let (browser, window) = try Self.host(size, corner: Self.corner(size))
        defer { Self.tearDown(browser, in: window) }
        let rest = Self.frames(browser)
        let pill = Self.frame(browser.pill)
        func check(_ what: String, pillToo: Bool = true) {
            browser.view.setNeedsLayout()
            browser.view.layoutIfNeeded()
            let now = Self.frames(browser)
            for (kind, frame) in rest { #expect(Self.same(now[kind]!, frame), "\(what): \(kind) \(now[kind]!) was \(frame)") }
            if pillToo { #expect(Self.same(Self.frame(browser.pill), pill), "\(what): pill \(Self.frame(browser.pill)) was \(pill)") }
        }
        for kind in [PageButton.newTab, .tabs, .messages, .forward] {
            browser.buttonBar.setVisibility(.hidden, for: kind, animatesAlpha: false)
            check("\(kind) gone")
            #expect(browser.buttonBar.button(kind).alpha == 0)
            let bar = browser.buttonBar
            #expect(!(bar.shownLeadingButtons + bar.shownTrailingButtons).contains { $0 === bar.button(kind) })
            bar.setVisibility(.shown, for: kind, animatesAlpha: false)
            check("\(kind) back")
        }
        browser.buttonBar.setPrivate(true)
        browser.pill.setPrivate(true)
        check("private")
        browser.sheetUI.isLaidOutOpen = true
        browser.updatePillRestConstraint()
        check("the field open", pillToo: false)
        let field = Self.frame(browser.pill)
        #expect(field.width >= (size.width > 900 ? 559.5 : 300), "room to type: \(field)")
        browser.sheetUI.isLaidOutOpen = false
        browser.updatePillRestConstraint()
        check("the field closed")
    }

    /// The tab row goes with the last tab and comes back with the next one, so the bar's height
    /// changes: the pill and the buttons stay where they are across it.
    @Test(arguments: [landscape, portrait])
    func theTabRowMovesNothingSideways(_ size: CGSize) async throws {
        let (browser, window) = try Self.host(size, corner: Self.corner(size))
        defer { Self.tearDown(browser, in: window) }
        _ = await browser.session.tabs.restoreSession()
        // Another suite's test may have run during the wait and put its own corner away or in place.
        BrowserViewController.debugStatusCorner = Self.corner(size)
        browser.tabsUI.isLaunchDone = true
        func places() -> [CGRect] {
            browser.view.setNeedsLayout()
            browser.view.layoutIfNeeded()
            let x = Self.frames(browser)
            return PageButton.allCases.map { x[$0]! } + [Self.frame(browser.pill)]
        }
        func open() throws -> Tab {
            let tab = browser.session.tabs.newTab(url: try #require(URL(string: "https://example.invalid/")), isPrivate: false)
            browser.show(tab)
            return tab
        }
        let tab = try open()
        let withTab = places()
        browser.closeTab(tab, offer: .undoOnly)
        let without = places()
        _ = try open()
        let again = places()
        for (index, frame) in withTab.enumerated() {
            for other in [without[index], again[index]] {
                #expect(abs(other.minX - frame.minX) <= 0.5 && abs(other.maxX - frame.maxX) <= 0.5, "\(index): \(other) was \(frame)")
            }
        }
    }

    /// Beside the side pane the pill takes the room between its neighbours, with the same 6 pt on both
    /// sides, at every width the pane rests at and in a private tab (owner: never a hole where a button
    /// would be; 2026-12-23: 94 pt stood empty on the pill's right). Where the page is wide enough the
    /// buttons before the pill stay where they are without the pane.
    @Test(arguments: [landscape, portrait], [UISemanticContentAttribute.unspecified, .forceRightToLeft])
    func besideTheSidePane(_ size: CGSize, _ direction: UISemanticContentAttribute) throws {
        let (browser, window) = try Self.host(size, corner: Self.corner(size), direction: direction)
        defer { Self.tearDown(browser, in: window) }
        let isRTL = direction == .forceRightToLeft
        let alone = Self.frames(browser)
        for section in [SidePaneSection.history, .messages, .find] {
            for width in SidePaneWidth.allCases {
                browser.sidePaneUI.restore(requested: false, section: section, restWidth: width, takesOver: false)
                #expect(browser.openSidePane(section, cause: .user))
                browser.settleSidePane()
                for isPrivate in [false, true] {
                    browser.buttonBar.setPrivate(isPrivate)
                    browser.pill.setPrivate(isPrivate)
                    browser.view.setNeedsLayout()
                    browser.view.layoutIfNeeded()
                    let lane = browser.duo.chromeLane.layoutFrame
                    let pill = Self.frame(browser.pill)
                    let x = Self.frames(browser)
                    let name = "\(section) \(width) private \(isPrivate): pill \(pill) lane \(lane)"
                    #expect(lane.width < size.width, "\(name)")
                    let left = x.values.filter { $0.midX < pill.midX }.map(\.maxX).max() ?? 0
                    let right = x.values.filter { $0.midX > pill.midX }.map(\.minX).min() ?? 0
                    print("PANE|\(Int(size.width))|\(isRTL ? "rtl" : "ltr")|\(name)|gaps \(pill.minX - left) \(right - pill.maxX)")
                    guard browser.buttonBar.pairSide != nil else { continue }
                    #expect(abs(pill.minX - left - 6) <= 0.5 && abs(right - pill.maxX - 6) <= 0.5, "\(name): \(left) \(right)")
                    // Mirrored, the pane is on the left and the status corner stays on the page's side: the
                    // buttons are the same, so the pill has the corner's 124 pt less (28 pt at the least).
                    // Plain ships no right-to-left language; what is held there is that nothing overlaps.
                    #expect(pill.width >= (isRTL ? 1 : 100), "\(name)")
                    let sorted = x.values.sorted { $0.minX < $1.minX }
                    for (a, b) in zip(sorted, sorted.dropFirst()) { #expect(a.maxX <= b.minX + 0.5, "\(name): \(a) \(b)") }
                    if !isRTL, pill.width > 201 {
                        for kind in [PageButton.back, .forward, .messages, .tabs] {
                            #expect(Self.same(x[kind]!, alone[kind]!), "\(name): \(kind) \(x[kind]!) was \(alone[kind]!)")
                        }
                    }
                }
                browser.buttonBar.setPrivate(false)
                browser.pill.setPrivate(false)
                browser.closeSidePane(animated: false, cause: .user)
                browser.settleSidePane()
            }
        }
    }

    /// As the pane slides the row follows the page's width in small steps: no button or edge of the
    /// pill jumps on the way, and the gaps beside the pill stay equal.
    @Test(arguments: [landscape, portrait])
    func theRowFollowsThePageWidth(_ size: CGSize) throws {
        let (browser, window) = try Self.host(size, corner: Self.corner(size))
        defer { Self.tearDown(browser, in: window) }
        #expect(browser.openSidePane(.history, cause: .user))
        browser.settleSidePane()
        browser.view.layoutIfNeeded()
        let end = browser.duo.chromeLane.layoutFrame.width
        // The slide's own way of moving the lane: only its constants change.
        browser.sidePaneUI.slideLane = (from: 0...end, fromOffset: 0, to: 0...end, toOffset: 0)
        browser.sidePaneUI.slideBoundsSize = browser.view.bounds.size
        defer { browser.sidePaneUI.slideLane = nil }
        var last: [CGFloat] = []
        for width in stride(from: end, through: size.width, by: 2) {
            browser.duo.laneWidth.constant = width
            browser.view.layoutIfNeeded()
            let pill = Self.frame(browser.pill)
            let x = Self.frames(browser)
            #expect(abs(pill.minX - x[.tabs]!.maxX - 6) <= 0.5 && abs(x[.newTab]!.minX - pill.maxX - 6) <= 0.5, "\(width): \(pill)")
            let now = PageButton.allCases.map { x[$0]!.minX } + [pill.minX, pill.maxX]
            for (a, b) in zip(last, now) { #expect(abs(a - b) <= 2.5, "\(width): \(b) was \(a)") }
            last = now
        }
    }

    /// Beside the tabs' sidebar (Tab Layout Left or Right) the pill stands in the middle of the page
    /// that is left wherever 200 pt fit there, else in the room between the buttons.
    @Test(arguments: [landscape, portrait], [TabLayout.left, .right])
    func besideTheSidebar(_ size: CGSize, _ tabs: TabLayout) throws {
        let (browser, window) = try Self.host(size, corner: Self.corner(size))
        defer { Self.tearDown(browser, in: window) }
        browser.duo.tabLayout = tabs
        browser.duo.sidebarRequest = .rail
        browser.updateDuoLayout()
        for _ in 0..<2 {
            browser.view.setNeedsLayout()
            browser.view.layoutIfNeeded()
        }
        #expect(browser.duo.layout?.sidebar == .rail)
        #expect(browser.buttonBar.sidebarToggle != nil)
        let lane = browser.duo.chromeLane.layoutFrame
        let pill = Self.frame(browser.pill)
        let bar = browser.buttonBar
        let shown = (bar.shownLeadingButtons + bar.shownTrailingButtons).map { $0.convert($0.bounds, to: browser.view) }
        for frame in shown { #expect(frame.maxX <= pill.minX - 5.5 || frame.minX >= pill.maxX + 5.5, "\(frame) pill \(pill)") }
        let left = (shown.filter { $0.midX < pill.midX }.map(\.maxX).max() ?? lane.minX) + 6
        let right = (shown.filter { $0.midX > pill.midX }.map(\.minX).min() ?? lane.maxX) - 6
        let atMiddle = 2 * min(lane.midX - left, right - lane.midX)
        #expect(pill.width >= 100, "pill \(pill) lane \(lane)")
        if atMiddle >= 200 || size.width > 900 {
            #expect(abs(pill.midX - lane.midX) <= 0.5, "pill \(pill) lane \(lane) buttons \(shown)")
        }
    }

    /// The status items stay at the right in a right-to-left layout, beside Back and Forward; the
    /// pair is then on the pill's other side, and the pill still in the middle.
    @Test(arguments: [landscape, portrait])
    func rightToLeft(_ size: CGSize) throws {
        let (browser, window) = try Self.host(size, corner: Self.corner(size), direction: .forceRightToLeft)
        defer { Self.tearDown(browser, in: window) }
        let x = Self.frames(browser)
        let pill = Self.frame(browser.pill)
        #expect(abs(pill.midX - size.width / 2) <= 0.5, "pill \(pill)")
        let order: [PageButton] = [.more, .newTab, .tabs, .messages, .forward, .back]
        for (a, b) in zip(order, order.dropFirst()) { #expect(x[a]!.maxX <= x[b]!.minX + 0.5, "\(a) before \(b)") }
        #expect(abs(pill.minX - x[.messages]!.maxX - 6) <= 0.5)
        #expect(abs(x[.back]!.maxX - (size.width - 132)) <= 0.5)
    }

    /// iPad: no corner, so the trailing group holds Messages and Tabs and the pill fills the room.
    @Test(arguments: [CGSize(width: 744, height: 1133), CGSize(width: 1376, height: 1032)])
    func iPadIsAsItWas(_ size: CGSize) throws {
        let (browser, window) = try Self.host(size, corner: nil)
        defer { Self.tearDown(browser, in: window) }
        let x = Self.frames(browser)
        #expect(browser.buttonBar.pairSide == nil)
        for (index, kind) in [PageButton.back, .forward].enumerated() { #expect(abs(x[kind]!.minX - 12 - 44 * CGFloat(index)) <= 0.5) }
        for (index, kind) in [PageButton.more, .newTab, .tabs, .messages].enumerated() {
            #expect(abs(x[kind]!.maxX - (size.width - 12 - 44 * CGFloat(index))) <= 0.5)
        }
        let pill = Self.frame(browser.pill)
        #expect(abs(pill.width - min(560, size.width - 300)) <= 0.5, "\(pill)")
    }

    /// The window loads with its screen's bar already due, where the other tests widen a window that
    /// has loaded: the first button update comes before the bar's constraints exist (2026-12-22: a
    /// crash at launch on every screen).
    @Test(arguments: LoadCase.all)
    func theWindowLoads(_ screen: LoadCase) throws {
        let (browser, window) = try Self.unloaded(corner: screen.hasCorner ? Self.corner(screen.size) : nil)
        defer { Self.tearDown(browser, in: window) }
        window.frame = CGRect(origin: .zero, size: screen.size)
        if screen.isRTL {
            window.semanticContentAttribute = .forceRightToLeft
            window.traitOverrides.layoutDirection = .rightToLeft
        }
        let sizeClass: UIUserInterfaceSizeClass = screen.isWide ? .regular : .compact
        window.traitOverrides.horizontalSizeClass = sizeClass
        window.traitOverrides.verticalSizeClass = .regular
        browser.duo.tabLayout = screen.tabs
        #expect(!browser.isViewLoaded)
        window.rootViewController = browser
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        #expect(browser.traitCollection.horizontalSizeClass == sizeClass)
        #expect(browser.duo.top.isPillOnTop == screen.isWide)
        #expect((browser.duo.top.cornerSide != nil) == screen.hasCorner)
        if !screen.hasCorner { #expect(browser.buttonBar.pairSide == nil) }
        let pill = Self.frame(browser.pill)
        #expect(pill.width >= 100 && browser.view.bounds.contains(pill), "pill \(pill)")
    }

    /// The open field and Cancel stand in the middle as one, so the sheet around them is in the
    /// middle of the screen, clear of the clock. Closed, the pill is back where it rested.
    @Test(arguments: LoadCase.all.filter { $0.isWide && $0.tabs == .above })
    func theOpenSheetStandsInTheMiddle(_ screen: LoadCase) throws {
        let corner = screen.hasCorner ? Self.corner(screen.size) : nil
        let (browser, window) = try Self.host(
            screen.size, corner: corner, direction: screen.isRTL ? .forceRightToLeft : .unspecified
        )
        defer { Self.tearDown(browser, in: window) }
        func layOut() {
            browser.updatePillRestConstraint()
            browser.view.setNeedsLayout()
            browser.view.layoutIfNeeded()
        }
        let rest = Self.frame(browser.pill)
        browser.sheetUI.isLaidOutOpen = true
        layOut()
        browser.layOutSearchSheet()
        let placement = try #require(browser.sheet.placement)
        let card = placement.card
        #expect(placement.style == .dropdown && placement.showsCancel)
        #expect(abs(card.midX - screen.size.width / 2) <= 0.5, "sheet \(card) in \(screen.size)")
        #expect(card.minX >= 0 && card.maxX <= (corner?.minX ?? screen.size.width) + 0.5, "clear of the clock: \(card)")
        let field = placement.field
        #expect(field.width >= (screen.size.width > 700 ? 559.5 : 300), "room to type: \(field)")
        #expect(abs((screen.isRTL ? card.maxX - field.maxX : field.minX - card.minX) - 8) <= 0.5)
        browser.sheetUI.isLaidOutOpen = false
        layOut()
        #expect(Self.same(Self.frame(browser.pill), rest), "\(Self.frame(browser.pill)) was \(rest)")
    }

    /// At the accessibility text sizes the open field takes its full width before the middle: upright
    /// from the page's edge to the clock, as wide as it was before the sheet stood in the middle
    /// ("Browse for…", lead, 2026-12-23). Where the full width fits in the middle it stays there. What is
    /// typed is as large as the field's height holds, never cut.
    @Test(arguments: [landscape, portrait], [UIContentSizeCategory.extraExtraExtraLarge, .accessibilityMedium, .accessibilityExtraExtraExtraLarge])
    func largeTextTakesTheRoom(_ size: CGSize, _ text: UIContentSizeCategory) throws {
        let (browser, window) = try Self.host(size, corner: Self.corner(size))
        defer { Self.tearDown(browser, in: window) }
        window.traitOverrides.preferredContentSizeCategory = text
        window.updateTraitsIfNeeded()
        browser.updateTraitsIfNeeded()
        browser.sheetUI.isLaidOutOpen = true
        browser.updatePillRestConstraint()
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()
        browser.layOutSearchSheet()
        let placement = try #require(browser.sheet.placement)
        let (card, field) = (placement.card, placement.field)
        print("LARGE|\(Int(size.width))|\(text.rawValue)|card \(card.minX) \(card.maxX)|field \(field.minX) \(field.maxX)")
        #expect(placement.showsCancel && card.maxX <= Self.corner(size).minX + 0.5, "clear of the clock: \(card)")
        if size == Self.portrait, text.isAccessibilityCategory {
            #expect(abs(field.minX - 12) <= 0.5, "from the page's edge: \(field)")
            #expect(abs(card.maxX - (size.width - 132)) <= 0.5, "to the clock: \(card)")
        } else {
            #expect(abs(card.midX - size.width / 2) <= 0.5, "in the middle: \(card)")
        }
        let line = try #require(browser.pill.textField.font).lineHeight
        #expect(line <= field.height, "a line of \(line) in \(field.height)")
    }

    struct LoadCase: Sendable, CustomTestStringConvertible {
        let name: String
        let size: CGSize
        let isWide: Bool
        let hasCorner: Bool
        var tabs = TabLayout.above
        var isRTL = false
        var testDescription: String { name }

        static let all: [LoadCase] = [
            LoadCase(name: "phone", size: CGSize(width: 402, height: 874), isWide: false, hasCorner: false),
            LoadCase(name: "Duo upright", size: portrait, isWide: true, hasCorner: true),
            LoadCase(name: "Duo on its side", size: landscape, isWide: true, hasCorner: true),
            LoadCase(name: "Duo, tabs at the left", size: landscape, isWide: true, hasCorner: true, tabs: .left),
            LoadCase(name: "Duo, tabs at the right", size: landscape, isWide: true, hasCorner: true, tabs: .right),
            LoadCase(name: "Duo, right to left", size: landscape, isWide: true, hasCorner: true, isRTL: true),
            LoadCase(name: "Duo upright, right to left", size: portrait, isWide: true, hasCorner: true, isRTL: true),
            LoadCase(name: "iPad mini", size: CGSize(width: 744, height: 1133), isWide: true, hasCorner: false),
            LoadCase(name: "iPad Pro on its side", size: CGSize(width: 1376, height: 1032), isWide: true, hasCorner: false),
        ]
    }

    /// Folded, opened and folded again: each bar's own order and places, with nothing left over.
    @Test func foldingAndBack() throws {
        let phone = CGSize(width: 402, height: 874)
        let (browser, window) = try Self.host(phone, corner: nil, wide: false)
        defer { Self.tearDown(browser, in: window) }
        let before = Self.frame(browser.pill)
        for _ in 0..<2 {
            BrowserViewController.debugStatusCorner = Self.corner(Self.landscape)
            Self.resize(browser, window, to: Self.landscape, wide: true)
            #expect(browser.buttonBar.pairSide == .leading)
            #expect(abs(Self.frame(browser.pill).midX - 475.5) <= 0.5)
            BrowserViewController.debugStatusCorner = nil
            Self.resize(browser, window, to: phone, wide: false)
            #expect(browser.buttonBar.pairSide == nil && browser.buttonBar.pairGroup.superview == nil)
            #expect(Self.same(Self.frame(browser.pill), before), "\(Self.frame(browser.pill)) was \(before)")
        }
    }

    /// Opened with Plain running: the closed Duo has the system's bar, so the glass bar joins the window
    /// again and its hidden buttons come back in the same pass. Each stands in its own slot. (The stack
    /// view that lost Tabs' slot there, 2026-12-23, did so only in a real fold: `ButtonBar.pairGroup`.)
    @Test(arguments: [landscape, portrait], [false, true])
    func openingTheFoldPutsEachButtonInItsSlot(_ size: CGSize, _ animated: Bool) throws {
        let (fresh, other) = try Self.host(size, corner: Self.corner(size))
        let wanted = Self.frames(fresh)
        Self.tearDown(fresh, in: other)
        let (browser, window) = try Self.host(CGSize(width: 466, height: 678), corner: nil, wide: false)
        defer { Self.tearDown(browser, in: window) }
        for _ in 0..<2 {
            for kind in PageButton.allCases { browser.buttonBar.setVisibility(.hidden, for: kind, animatesAlpha: false) }
            browser.buttonBar.removeFromSuperview()
            BrowserViewController.debugStatusCorner = Self.corner(size)
            func open() {
                Self.resize(browser, window, to: size, wide: true)
                browser.updateBarMode()
                for kind in PageButton.allCases { browser.buttonBar.setVisibility(.shown, for: kind, animatesAlpha: false) }
                browser.view.layoutIfNeeded()
            }
            if animated { UIView.animate(withDuration: 0.2) { open() } } else { open() }
            for (kind, frame) in Self.frames(browser) {
                #expect(Self.same(frame, wanted[kind]!), "\(kind) \(frame), wanted \(wanted[kind]!)")
            }
            BrowserViewController.debugStatusCorner = nil
            Self.resize(browser, window, to: CGSize(width: 466, height: 678), wide: false)
        }
    }

    /// Nothing in the pill touches anything else at the upright width, whatever the page has to show:
    /// no glyph to three, short names and long, Not Secure, private, the largest text.
    @Test(arguments: [UIContentSizeCategory.large, .accessibilityExtraExtraExtraLarge])
    func nothingInThePillTouches(_ text: UIContentSizeCategory) throws {
        for host in ["x.com", "apple.com", "stackoverflow.com", "developer.apple.com", "nationalgeographic.com", "localhost"] {
            for (notSecure, isPrivate) in [(false, false), (true, false), (false, true), (true, true)] {
                for glyphs in 0...3 {
                    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 200))
                    let pill = AddressPill(frame: CGRect(x: 20, y: 80, width: 217, height: 44))
                    window.addSubview(pill)
                    window.isHidden = false
                    defer { window.isHidden = true }
                    window.traitOverrides.preferredContentSizeCategory = text
                    window.updateTraitsIfNeeded()
                    if isPrivate {
                        pill.isPrivateTint = true
                        pill.setPrivate(true)
                    }
                    pill.fitsNarrowRow = true
                    pill.shortensWarning = true
                    pill.display(url: try #require(URL(string: "\(notSecure ? "http" : "https")://\(host)/a")), notSecure: notSecure)
                    pill.setReload(.reload)
                    pill.setComments(glyphs >= 1)
                    if glyphs >= 2 { pill.setPageAppearance(.shown(.dark), isOwn: false, menu: nil, animated: false) }
                    if glyphs >= 3 { pill.setListen(.playing, menu: nil) }
                    pill.setNeedsLayout()
                    pill.layoutIfNeeded()
                    let name = "\(host) notSecure \(notSecure) private \(isPrivate) glyphs \(glyphs)"
                    let label = pill.hostLabelView.convert(pill.hostLabelView.bounds, to: pill)
                    var shown: [(String, CGRect)] = [("host", label)]
                    func visit(_ view: UIView) {
                        if let button = view as? UIButton, button.alpha > 0.01, !button.isHidden, button.isUserInteractionEnabled {
                            shown.append((button.accessibilityIdentifier ?? "?", button.convert(button.bounds, to: pill)))
                            #expect(button.bounds.width >= 43.5, "\(name): a whole target")
                        }
                        view.subviews.forEach(visit)
                    }
                    visit(pill)
                    for i in shown.indices {
                        #expect(pill.bounds.insetBy(dx: -0.5, dy: -100).contains(shown[i].1), "\(name): \(shown[i])")
                        for j in shown.indices where j > i {
                            #expect(shown[i].1.maxX <= shown[j].1.minX + 0.5 || shown[j].1.maxX <= shown[i].1.minX + 0.5, "\(name): \(shown[i]) \(shown[j])")
                        }
                    }
                    #expect(label.width > 20, "\(name): the name shows")
                    // In the middle while it fits there between what shows.
                    let left = shown.dropFirst().filter { $0.1.midX < 108.5 }.map(\.1.maxX).max() ?? 16
                    let right = shown.dropFirst().filter { $0.1.midX > 108.5 }.map(\.1.minX).min() ?? 201
                    if 108.5 - label.width / 2 > left + 5, 108.5 + label.width / 2 < right - 5 {
                        #expect(abs(label.midX - 108.5) <= 1, "\(name): \(label) between \(left) and \(right)")
                    }
                }
            }
        }
    }

    /// The empty tab's words are never cut in the upright pill, also after the private mark ("Search or
    /// enter add…", 2026-12-23): there they draw a little smaller.
    @Test(arguments: [false, true])
    func thePlaceholderIsWhole(_ isPrivate: Bool) throws {
        let (browser, window) = try Self.host(Self.portrait, corner: Self.corner(Self.portrait))
        defer { Self.tearDown(browser, in: window) }
        let pill = browser.pill
        pill.isPrivateTint = isPrivate
        pill.setPrivate(isPrivate)
        pill.display(url: nil, notSecure: false)
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()
        pill.layoutIfNeeded()
        let label = pill.hostLabelView
        let wanted = label.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: 44)).width
        print("PLACEHOLDER|private \(isPrivate)|wants \(wanted) has \(label.bounds.width)")
        #expect(label.adjustsFontSizeToFitWidth)
        #expect(wanted * CGFloat(FixedChoices.topBarPlaceholderMinScale) <= label.bounds.width, "wants \(wanted), has \(label.bounds.width)")
        pill.display(url: try #require(URL(string: "https://apple.com/")), notSecure: false)
        pill.layoutIfNeeded()
        #expect(!label.adjustsFontSizeToFitWidth, "an address keeps its own fitting")
    }

    // MARK: Helpers

    private static func same(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= 0.5 && abs(a.maxX - b.maxX) <= 0.5 && abs(a.minY - b.minY) <= 0.5
    }

    private static func frame(_ view: UIView) -> CGRect {
        CGRect(x: view.center.x - view.bounds.width / 2, y: view.center.y - view.bounds.height / 2, width: view.bounds.width, height: view.bounds.height)
    }

    private static func frames(_ browser: BrowserViewController) -> [PageButton: CGRect] {
        Dictionary(uniqueKeysWithValues: PageButton.allCases.map { kind in
            let button = browser.buttonBar.button(kind)
            return (kind, button.convert(button.bounds, to: browser.view))
        })
    }

    private static func resize(_ browser: BrowserViewController, _ window: UIWindow, to size: CGSize, wide: Bool) {
        window.frame = CGRect(origin: .zero, size: size)
        let sizeClass: UIUserInterfaceSizeClass = wide ? .regular : .compact
        for overrides in [window.traitOverrides, browser.traitOverrides] {
            var overrides = overrides
            overrides.horizontalSizeClass = sizeClass
            overrides.verticalSizeClass = .regular
        }
        window.updateTraitsIfNeeded()
        browser.updateTraitsIfNeeded()
        window.layoutIfNeeded()
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()
    }

    /// A browser whose view has not loaded, and a window for it.
    private static func unloaded(corner: CGRect?) throws -> (BrowserViewController, UIWindow) {
        let database = try AppDatabase.inMemory()
        let stores = AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil))
        let session = BrowserSession(database: { database }, stores: stores, tabStates: nil)
        let data = LiveAddressBarData()
        let browser = BrowserViewController(
            session: session, data: data, sheets: FeatureSheets(addressBar: data), launch: .search, onLaunchReady: {}
        )
        BrowserViewController.debugStatusCorner = corner
        // Another test's side pane, remembered for the scene, is not this one's.
        browser.sidePaneUI.didRestore = true
        browser.pill.textField.isEnabled = false
        return (browser, UIWindow(frame: .zero))
    }

    /// A browser at rest (no field open) with every button of the row showing.
    private static func host(
        _ size: CGSize, corner: CGRect?, wide: Bool = true, direction: UISemanticContentAttribute = .unspecified
    ) throws -> (BrowserViewController, UIWindow) {
        let (browser, window) = try unloaded(corner: corner)
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = browser
        window.makeKeyAndVisible()
        if direction != .unspecified {
            window.semanticContentAttribute = direction
            window.traitOverrides.layoutDirection = direction == .forceRightToLeft ? .rightToLeft : .leftToRight
            browser.view.semanticContentAttribute = direction
        }
        resize(browser, window, to: size, wide: wide)
        // The way the app closes the field: the mode ends too, and only then does the bar come back
        // from the alpha it had beside the open field.
        browser.applyEditingLayout(false, animated: false)
        browser.sheetUI.driver.stop()
        if browser.sheetUI.isLaidOutOpen {
            browser.sheetUI.isLaidOutOpen = false
            browser.updatePillRestConstraint()
        }
        if wide { for kind in PageButton.allCases { browser.buttonBar.setVisibility(.shown, for: kind, animatesAlpha: false) } }
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()
        return (browser, window)
    }

    private static func tearDown(_ browser: BrowserViewController, in window: UIWindow) {
        if browser.sidePaneUI.isRequested { browser.closeSidePane(animated: false, cause: .user) }
        BrowserViewController.debugStatusCorner = nil
        browser.sheetUI.driver.stop()
        browser.pill.textField.resignFirstResponder()
        window.isHidden = true
        window.rootViewController = nil
    }
}
#endif
