#if canImport(UIKit)
import BrowserCore
import DesignSystem
import Testing
import UIKit
@testable import TabGalleryUI

/// The relief on the real start screen: its pictures, and the live views left exactly as they were.
@MainActor @Suite(.serialized) struct StartReliefViewTests {
    static let phone = CGSize(width: 402, height: 874)

    /// The three papers the relief is pressed into. Private is no variant: every test here has it.
    enum Sheet: String, CaseIterable { case light, dark, pine }

    static func start(
        _ size: CGSize = phone, _ sheet: Sheet = .light, resting: Bool = true
    ) -> (window: UIWindow, view: EmptyTabView) {
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        window.overrideUserInterfaceStyle = sheet == .dark ? .dark : .light
        let view = EmptyTabView(resting: resting)
        view.frame = window.bounds
        view.restingInsets = UIEdgeInsets(top: 62, left: 0, bottom: 34, right: 0)
        view.bottomReserve = Metrics.favoriteTile + Metrics.rowHeight * 2
        view.buttonTitle = "Search"
        if sheet == .pine {
            view.setPrivate(true)
            view.message = "Plain keeps no history of private tabs."
            view.setShortcuts([.init(id: "start.regularTab", title: "Leave Private", symbol: Glyph.leavePrivate.rawValue, action: {})])
        } else {
            view.setShortcuts([
                .init(id: "start.privateTab", title: "Private Tab", symbol: Glyph.privateBrowsing.rawValue, action: {}),
                .init(id: "start.import", title: "Import", symbol: "square.and.arrow.down", action: {}),
            ])
        }
        window.addSubview(view)
        window.isHidden = false
        window.layoutIfNeeded()
        view.layoutIfNeeded()
        return (window, view)
    }

    static func ready(_ view: EmptyTabView) async throws -> StartRelief {
        let relief = view.reliefForTests
        let scene = try #require(view.reliefScene())
        await withCheckedContinuation { done in relief.prepare(scene) { done.resume() } }
        #expect(relief.isReady(for: scene) && relief.take(scene))
        return relief
    }

    /// Every opacity under the start screen, in order.
    private func values(_ layer: CALayer) -> [Float] {
        [layer.opacity, layer.shadowOpacity] + (layer.sublayers ?? []).flatMap(values)
    }

    @Test(arguments: Sheet.allCases) func afterAWayInAndBackEveryLayerIsAsItWas(_ sheet: Sheet) async throws {
        let (window, view) = Self.start(Self.phone, sheet)
        defer { window.isHidden = true }
        let content = view.mark.superview!
        let before = values(content.layer)
        let relief = try await Self.ready(view)
        #expect(values(content.layer) == before)
        relief.settle(up: false)
        #expect(values(content.layer) != before)
        relief.settle(up: true)
        #expect(values(content.layer) == before)
        relief.play(up: false, from: CACurrentMediaTime())
        relief.play(up: true, from: CACurrentMediaTime())
        #expect(values(content.layer) == before)
        #expect(relief.isPlaying)
        relief.drop()
        #expect(values(content.layer) == before)
        #expect(relief.bytes == 0)
    }

    @Test(arguments: Sheet.allCases) func thePicturesStaySmall(_ sheet: Sheet) async throws {
        let (window, view) = Self.start(Self.phone, sheet)
        defer { window.isHidden = true }
        let relief = try await Self.ready(view)
        #expect(relief.bytes > 500_000)
        #expect(relief.bytes < 3_000_000)
        #expect(relief.isOnDisk, "they wait outside memory, so the background keeps them")
        relief.drop()
        #expect(!relief.isOnDisk)
    }

    /// The pictures belong to one look: another appearance or another place is another key.
    @Test func theKeySaysWhatThePicturesShow() throws {
        let (a, light) = Self.start(), (b, dark) = Self.start(Self.phone, .dark), (c, small) = Self.start(CGSize(width: 375, height: 667)),
            (d, pine) = Self.start(Self.phone, .pine)
        defer { for w in [a, b, c, d] { w.isHidden = true } }
        let keys = try [light, dark, small, pine].map { try #require($0.reliefScene()).key }
        #expect(Set(keys).count == 4)
        #expect(try #require(light.reliefScene()).key == keys[0])
    }

    /// The words fade in last, and nothing with its own color waits for them.
    @Test(arguments: Sheet.allCases) func noColorWaitsForTheWords(_ sheet: Sheet) throws {
        let (window, view) = Self.start(Self.phone, sheet)
        defer { window.isHidden = true }
        let scene = try #require(view.reliefScene())
        let captions = try #require(scene.words[.captions]), symbols = try #require(scene.shapes[.shortcuts]).tracks.map(\.layer)
        #expect(!symbols.isEmpty && captions.count == symbols.count)
        for symbol in symbols {
            for layer in sequence(first: symbol, next: \.superlayer) { #expect(!captions.contains { $0 === layer }) }
        }
    }

    @Test func anOfferKeepsThePlainMotion() {
        let (window, view) = Self.start()
        defer { window.isHidden = true }
        view.setOffer(.init(message: "m", buttonTitle: "b", buttonID: "b", closeID: "c", action: {}, close: {}), animated: false)
        #expect(view.reliefScene() == nil)
    }

    // MARK: The live screen

    /// A live start screen with its pictures made from a resting copy, as the shell does it.
    private static func live(_ sheet: Sheet) async throws -> (window: UIWindow, view: EmptyTabView, copyWindow: UIWindow) {
        let (window, view) = start(phone, sheet, resting: false), (copyWindow, copy) = start(phone, sheet)
        copy.restingInsets = view.safeAreaInsets
        copy.layoutIfNeeded()
        #expect(copy.reliefScene()?.key == view.reliefScene()?.key, "the copy's pictures are the live view's")
        view.prepareImprint(from: copy)
        // A bounded poll for the pictures, made off the main thread.
        for _ in 0..<250 where view.reliefForTests.key == nil { try await Task.sleep(for: .milliseconds(20)) }
        try #require(view.reliefForTests.key != nil)
        return (window, view, copyWindow)
    }

    /// The same way in and out on every paper: the same times, the same taps.
    @Test(arguments: Sheet.allCases) func searchPressesItInAndLetsItUpAgain(_ sheet: Sheet) async throws {
        guard EmptyTabView.imprintPlays else { return }
        let (window, view, other) = try await Self.live(sheet)
        defer { for w in [window, other] { w.isHidden = true } }
        var felt: [HapticFigure] = []
        view.imprintFigures = { if let figure = $0 { felt.append(figure) } }
        let place = view.mark.convert(view.mark.bounds, to: view)
        #expect(view.takeImprint())
        view.isSearchFieldActive = true
        #expect(view.showsButtons, "the buttons wait for the sheet and sink with it")
        view.setReceded(true, animated: true)
        view.sink(at: CACurrentMediaTime())
        #expect(view.isImprinted && !view.showsButtons && !view.takesTouches)
        #expect(view.reliefForTests.isPlaying)
        view.setReceded(false, animated: true)
        view.isSearchFieldActive = false
        #expect(view.showsButtons && view.takesTouches && !view.isImprinted)
        #expect(view.mark.convert(view.mark.bounds, to: view) == place)
        #expect(felt.map(\.name) == ["startIn", "startOut"] || felt.map(\.name) == ["startIn"])
        #expect(felt.allSatisfy { $0.keepsLimits() && $0.taps.count == 1 })
        #expect(felt.first?.taps.first?.style == .soft)
    }

    @Test(arguments: Sheet.allCases) func aNewTabIsBlankPaperAndThenMade(_ sheet: Sheet) async throws {
        guard EmptyTabView.imprintPlays else { return }
        let (window, view, other) = try await Self.live(sheet)
        defer { for w in [window, other] { w.isHidden = true } }
        var felt: [HapticFigure] = []
        view.imprintFigures = { figure in
            if let figure { felt.append(figure) } else if !felt.isEmpty { Issue.record("silenced") }
        }
        #expect(view.takeImprint(blank: true))
        #expect(view.reliefForTests.isUnder)
        view.isSearchFieldActive = true
        #expect(view.takeImprint(), "the field that opens takes the paper as it is")
        #expect(view.reliefForTests.isUnder)
        view.setReceded(true, animated: true)
        let now = CACurrentMediaTime()
        view.make(at: now)
        view.sink(at: now + FixedChoices.newTabSheetDelay)
        #expect(view.reliefForTests.share(of: .button, at: now + 0.499) > 0.5)
        #expect(view.reliefForTests.share(of: .mark, at: now + 0.499) == 1)
        #expect(view.reliefForTests.share(of: .mark, at: now + 0.7) == 0)
        // The keyboard's word and a layout ask again for the same start: that silences nothing.
        view.sink(at: now + FixedChoices.newTabSheetDelay)
        // Two taps as it is made, none as it goes under.
        #expect(felt.map(\.name) == ["startMade"])
        #expect(felt.first?.taps.map(\.style) == [.soft, .light])
        #expect(felt.allSatisfy { $0.keepsLimits() })
        // Its window going, as the test ends, does cancel.
        view.imprintFigures = nil
    }

    /// A key at once: the taps of a start screen that never came up are off.
    @Test(arguments: Sheet.allCases) func aSheetBroughtEarlySilencesTheMaking(_ sheet: Sheet) async throws {
        guard EmptyTabView.imprintPlays else { return }
        let (window, view, other) = try await Self.live(sheet)
        defer { for w in [window, other] { w.isHidden = true } }
        var felt: [HapticFigure?] = []
        view.imprintFigures = { felt.append($0) }
        #expect(view.takeImprint(blank: true))
        let now = CACurrentMediaTime()
        view.make(at: now)
        view.sink(at: now + 0.05)
        #expect(felt.count == 2 && felt.last == .some(nil), "cancelled: \(felt.map { $0?.name })")
    }

    enum Ends: CaseIterable { case turned, hidden }

    /// Turned, or gone behind a page, on its way up: whole at once, and no tap comes later.
    @Test(arguments: Ends.allCases) func whatEndsTheMotionEndsItsTaps(_ how: Ends) async throws {
        guard EmptyTabView.imprintPlays else { return }
        let (window, view, other) = try await Self.live(.light)
        defer { for w in [window, other] { w.isHidden = true } }
        var felt: [HapticFigure?] = []
        view.imprintFigures = { felt.append($0) }
        #expect(view.takeImprint(blank: true))
        view.make(at: CACurrentMediaTime())
        #expect(view.isPaperMoving && felt.last??.name == "startMade")
        switch how {
        case .turned:
            view.frame.size = CGSize(width: view.bounds.height, height: view.bounds.width)
            view.layoutIfNeeded()
        case .hidden: view.isHidden = true
        }
        #expect(felt.last == .some(nil) && !view.isPaperMoving)
        #expect(view.reliefForTests.share(of: .mark) == 1)
    }

    enum Before: CaseIterable { case under, sinking, making, plain }

    /// A finger takes the sheet, whatever the start screen was doing: whole at once and unfelt, and it
    /// stays so when the pictures go. Under the sheet again it is under the paper.
    @Test(arguments: Sheet.allCases, Before.allCases) func aFingerFindsItWhole(_ sheet: Sheet, _ before: Before) async throws {
        guard EmptyTabView.imprintPlays else { return }
        let (window, view, other) = try await Self.live(sheet)
        defer { for w in [window, other] { w.isHidden = true } }
        let content = view.mark.superview!, rest = values(content.layer)
        var felt: [HapticFigure?] = []
        if before != .plain { #expect(view.takeImprint(blank: before == .making)) }
        view.isSearchFieldActive = true
        view.setReceded(true, animated: false)
        switch before {
        case .under: view.sinkAtOnce()
        case .sinking: view.sink(at: CACurrentMediaTime())
        case .making:
            view.make(at: CACurrentMediaTime())
            view.sink(at: CACurrentMediaTime() + FixedChoices.newTabSheetDelay)
        case .plain: #expect(content.alpha == 0)
        }
        view.imprintFigures = { felt.append($0) }
        view.stand()
        #expect(view.stands && !view.isPaperMoving && view.showsButtons && !view.takesTouches)
        #expect(values(content.layer) == rest)
        // What was planned for the sheet it was under is off.
        view.make(at: CACurrentMediaTime())
        view.sink(at: CACurrentMediaTime())
        #expect(values(content.layer) == rest && !view.isPaperMoving)
        if before == .sinking { view.dropImprints() }
        #expect(values(content.layer) == rest)
        #expect(felt.allSatisfy { $0 == nil }, "nothing is felt")
        view.cover()
        #expect(!view.stands)
        if before == .under || before == .making { #expect(view.reliefForTests.isUnder) }
        view.setReceded(true, animated: false)
        #expect((content.alpha == 0 || view.reliefForTests.isUnder) && !view.takesTouches)
    }

    /// Let go down: the sheet leaves, and the start screen has nothing left to do.
    @Test(arguments: Sheet.allCases) func letGoDownNothingMorePlays(_ sheet: Sheet) async throws {
        guard EmptyTabView.imprintPlays else { return }
        let (window, view, other) = try await Self.live(sheet)
        defer { for w in [window, other] { w.isHidden = true } }
        #expect(view.takeImprint())
        view.isSearchFieldActive = true
        view.setReceded(true, animated: true)
        view.sinkAtOnce()
        view.stand()
        var felt: [HapticFigure] = []
        view.imprintFigures = { if let figure = $0 { felt.append(figure) } }
        view.setReceded(false, animated: true)
        view.isSearchFieldActive = false
        #expect(!view.isPaperMoving && felt.isEmpty && view.showsButtons && view.takesTouches && !view.isImprinted && !view.stands)
    }

    /// Its pictures gone while it is under the sheet, or its shortcuts changed: nothing shows there,
    /// and it comes back the plain way, whole.
    @Test(arguments: Sheet.allCases, [true, false]) func losingThePicturesUnderTheSheetShowsNothing(_ sheet: Sheet, dropped: Bool) async throws {
        guard EmptyTabView.imprintPlays else { return }
        let (window, view, other) = try await Self.live(sheet)
        defer { for w in [window, other] { w.isHidden = true } }
        #expect(view.takeImprint())
        view.isSearchFieldActive = true
        view.setReceded(true, animated: true)
        view.sink(at: CACurrentMediaTime())
        if dropped { view.dropImprints() } else { view.setShortcuts([]) }
        #expect(!view.isImprinted && view.mark.superview?.alpha == 0)
        view.setReceded(false, animated: false)
        view.isSearchFieldActive = false
        #expect(view.mark.superview?.alpha == 1 && view.mark.alpha == 1)
    }

    /// Stills at one share for every shape, for the eye: attached to the run, cream, night and Pine
    /// at the same moments.
    @Test(arguments: [("phone", CGSize(width: 402, height: 874)), ("duo-inner", CGSize(width: 960, height: 690)), ("ipad", CGSize(width: 1210, height: 834))])
    func stills(_ screen: (name: String, size: CGSize)) async throws {
        for sheet in Sheet.allCases {
            let (window, view) = Self.start(screen.size, sheet)
            defer { window.isHidden = true }
            // The paper's tile is made off the main thread, and nothing reports it to a view.
            try await Task.sleep(for: .milliseconds(500))
            let relief = try await Self.ready(view)
            relief.debugPlace(StartReliefMotion.breaks / StartReliefMotion.rests)
            try record(view, "\(screen.name)-\(sheet.rawValue)-imprint")
            for (name, share) in [("half", 0.43), ("nearly", 0.7), ("rest", 1.0)] {
                relief.debugPlace(share)
                try record(view, "\(screen.name)-\(sheet.rawValue)-\(name)")
            }
        }
    }

    private func record(_ view: UIView, _ name: String) throws {
        CATransaction.flush()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        let image = UIGraphicsImageRenderer(size: view.bounds.size, format: format).image { context in
            // The layers themselves: a package test has no scene, so the screen's own copy is blank.
            view.layer.render(in: context.cgContext)
        }
        Attachment.record(try #require(image.pngData()), named: "relief-\(name).png")
    }
}
#endif
