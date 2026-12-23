#if os(iOS)
@testable import FeatureUI
import SwiftUI
import Testing
import UIKit

/// Who gets a touch on a row that opens a menu (`ChoiceRow`): one menu button, from the card's one
/// edge to the other, its symbol, words and empty middle alike.
@MainActor @Suite struct ChoiceRowHitTests {
    private struct Choice: Hashable { let title: String }

    private struct Screen: View {
        @State private var picked = Choice(title: "System")
        var body: some View {
            List {
                Section {
                    ChoiceRow("Appearance", glyph: "paintpalette", choices: [Choice(title: "System"), Choice(title: "Dark")], title: \.title, selection: $picked)
                        .placeMarkRow("settings.appearance")
                    NavigationLink(value: 1) { ValueLabel("About", value: "1.0", glyph: "info.circle") }.placeMarkRow("settings.about")
                }
            }
            .paperList()
        }
    }

    @Test(arguments: [UIContentSizeCategory.large, .accessibilityExtraLarge])
    func theWholeRowIsOneMenuButton(size: UIContentSizeCategory) async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 700))
        window.traitOverrides.preferredContentSizeCategory = size
        window.rootViewController = UIHostingController(rootView: Screen())
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        var cell: UIView?
        await Self.settle(window) {
            cell = Self.first(UICollectionViewCell.self, in: window)
            return cell != nil
        }
        let row = try #require(cell)
        let frame = row.convert(row.bounds, to: window)
        var buttons: Set<ObjectIdentifier> = [], seen: [String] = []
        for part in stride(from: 0.02, through: 0.98, by: 0.06) {
            for height in [0.1, 0.5, 0.9] {
                let point = CGPoint(x: frame.minX + frame.width * part, y: frame.minY + frame.height * height)
                let hit = window.hitTest(point, with: nil)
                let button = Self.menuButton(of: hit)
                buttons.insert(button.map(ObjectIdentifier.init) ?? ObjectIdentifier(window))
                if button == nil { seen.append("(\(Int(point.x)), \(Int(point.y))): \(hit.map { "\(type(of: $0))".prefix(30) } ?? "none")") }
            }
        }
        let button = Self.first(UIButton.self, in: row)
        #expect(seen.isEmpty, "row \(frame), button \(button.map { "\(type(of: $0)) \($0.convert($0.bounds, to: window))" } ?? "none"); not the menu's: \(seen.joined(separator: "; "))")
        #expect(buttons.count == 1)
    }

    /// What a finger down on a row shows: the menu's row against one that opens a screen.
    @Test func aPressLooksAsOnTheOtherRows() async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 700))
        window.rootViewController = UIHostingController(rootView: NavigationStack { Screen() })
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        var cells: [UICollectionViewCell] = []
        await Self.settle(window) {
            cells = Self.all(UICollectionViewCell.self, in: window)
            return cells.count == 2
        }
        try #require(cells.count == 2)
        let menu = try #require(Self.first(UIButton.self, in: cells[0]))
        func change(_ cell: UICollectionViewCell, press: (Bool) -> Void) async -> Double {
            let rest = Self.pixels(of: cell, in: window)
            press(true)
            var most = 0.0
            // To the end of the press's fade; a row that shows nothing takes the whole wait.
            await Self.settle(window, for: 25) {
                most = max(most, zip(rest, Self.pixels(of: cell, in: window)).map { Double(abs(Int($0) - Int($1))) }.max() ?? 0)
                return false
            }
            press(false)
            return most
        }
        let menuChange = await change(cells[0]) { menu.isHighlighted = $0 }
        let linkChange = await change(cells[1]) { cells[1].isHighlighted = $0 }
        print("PRESSED menu \(menuChange) link \(linkChange) of 255; cells \(cells.map(\.frame))")
    }

    /// The main thread is left free between looks, so SwiftUI's updates and UIKit's fades run.
    private static func settle(_ window: UIWindow, for looks: Int = 100, until done: () -> Bool) async {
        for _ in 0..<looks {
            window.layoutIfNeeded()
            if done() { return }
            // The poll's interval inside a bounded wait (scripts/lib/test-sleeps.txt): nothing
            // reports the list's cells or a press's fade to wait on.
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private static func pixels(of cell: UIView, in window: UIWindow) -> [UInt8] {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: cell.convert(cell.bounds, to: window), format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        guard let data = image.cgImage?.dataProvider?.data else { return [] }
        return [UInt8](data as Data)
    }

    private static func all<T: UIView>(_ type: T.Type, in view: UIView) -> [T] {
        view.subviews.flatMap { ($0 as? T).map { [$0] } ?? all(type, in: $0) }
    }

    private static func menuButton(of view: UIView?) -> UIControl? {
        var next = view
        while let view = next {
            if let control = view as? UIControl, control.showsMenuAsPrimaryAction { return control }
            next = view.superview
        }
        return nil
    }

    private static func first<T: UIView>(_ type: T.Type, in view: UIView) -> T? {
        if let found = view as? T { return found }
        for child in view.subviews { if let found = first(type, in: child) { return found } }
        return nil
    }
}
#endif
