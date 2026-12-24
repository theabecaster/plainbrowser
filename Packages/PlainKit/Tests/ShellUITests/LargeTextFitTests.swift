#if canImport(UIKit)
import BrowserCore
import DesignSystem
@testable import ShellUI
import Testing
import UIKit

/// What broke at the accessibility text sizes (large-text-fit, 2026-12-21): the Page Appearance
/// question's words, the suggestion rows' icons and the page sheet's chevron. The normal sizes
/// keep their layout.
@MainActor
struct LargeTextFitTests {
    nonisolated static let accessibility: [UIContentSizeCategory] = [
        .accessibilityMedium, .accessibilityLarge, .accessibilityExtraLarge, .accessibilityExtraExtraLarge,
        .accessibilityExtraExtraExtraLarge,
    ]

    private func window(_ category: UIContentSizeCategory, width: CGFloat = 402) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 874))
        window.traitOverrides.preferredContentSizeCategory = category
        window.isHidden = false
        return window
    }

    private func all<T: UIView>(_ type: T.Type, in view: UIView) -> [T] {
        view.subviews.flatMap { ([$0 as? T].compactMap { $0 }) + all(type, in: $0) }
    }

    /// The widest single word of `text` in `font`.
    private func widestWord(_ text: String, _ font: UIFont) -> CGFloat {
        text.split(separator: " ").map { NSAttributedString(string: String($0), attributes: [.font: font]).size().width }.max() ?? 0
    }

    private func card(_ category: UIContentSizeCategory, width: CGFloat) throws -> (UIWindow, DarkPagesSuggestionView) {
        let window = window(category, width: width + 2 * Spacing.l)
        let card = DarkPagesSuggestionView()
        card.translatesAutoresizingMaskIntoConstraints = false
        window.addSubview(card)
        NSLayoutConstraint.activate([
            card.leadingAnchor.constraint(equalTo: window.leadingAnchor, constant: Spacing.l),
            card.widthAnchor.constraint(equalToConstant: width),
            card.topAnchor.constraint(equalTo: window.topAnchor),
        ])
        window.layoutIfNeeded()
        return (window, card)
    }

    /// 343 pt is the SE's window less its margins, 370 the iPhone 17's.
    @Test(arguments: accessibility, [CGFloat(343), 370])
    func theQuestionNeverBreaksAWord(category: UIContentSizeCategory, width: CGFloat) throws {
        let (window, card) = try card(category, width: width)
        defer { window.isHidden = true }
        let labels = all(UILabel.self, in: card).filter { $0.text?.isEmpty == false }
        #expect(labels.count >= 4, "the title, the question and two answers")
        for label in labels {
            let text = try #require(label.text)
            #expect(label.bounds.width + 0.5 >= widestWord(text, label.font), "\(text) in \(label.bounds.width) pt")
        }
        // Each answer stays on one line, whole, on the card.
        for button in all(UIButton.self, in: card) {
            let label = try #require(button.titleLabel)
            let text = try #require(label.text)
            #expect(label.bounds.width + 0.5 >= NSAttributedString(string: text, attributes: [.font: label.font!]).size().width, "\(text)")
            #expect(card.bounds.contains(button.convert(button.bounds, to: card)), "\(text) is on the card")
        }
    }

    /// Beside a side pane the open Duo's pill is 119 pt: the answers stand one over the other sooner
    /// than one breaks inside. At the largest size the card is 387 pt there, a few points more than
    /// the English answers need for one row.
    @Test(arguments: [(UIContentSizeCategory.large, CGFloat(160)), (.large, 235), (.large, 353), (.extraExtraExtraLarge, 160),
                      (.extraExtraExtraLarge, 235), (.extraExtraExtraLarge, 300), (.accessibilityExtraLarge, 345),
                      (.accessibilityExtraLarge, 349), (.accessibilityExtraLarge, 353), (.accessibilityExtraLarge, 357), (.accessibilityExtraLarge, 361), (.accessibilityExtraLarge, 371),
                      (.accessibilityExtraLarge, 379), (.accessibilityExtraLarge, 387), (.accessibilityExtraLarge, 395)])
    func theAnswersStayWhole(category: UIContentSizeCategory, width: CGFloat) throws {
        let (window, card) = try card(category, width: width)
        defer { window.isHidden = true }
        try expectWholeAnswers(card)
        // The app lays it out more than once on its way to its width: no earlier one leaves a mark.
        let across = try #require(card.constraints.first { $0.firstItem === card && $0.firstAttribute == .width && $0.secondItem == nil })
        for other in [CGFloat(120), 250, 420] {
            across.constant = other
            window.layoutIfNeeded()
            across.constant = width
            window.layoutIfNeeded()
            try expectWholeAnswers(card)
        }
    }

    private func expectWholeAnswers(_ card: UIView) throws {
        for button in all(UIButton.self, in: card) {
            let label = try #require(button.titleLabel)
            let text = try #require(label.text)
            let whole = NSAttributedString(string: text, attributes: [.font: label.font!]).size()
            #expect(label.bounds.width + 0.5 >= whole.width && label.bounds.height < 1.5 * whole.height, "\(text) in \(label.bounds.size)")
            #expect(card.bounds.contains(button.convert(button.bounds, to: card)), "\(text) is on the card")
        }
    }

    @Test(arguments: [(UIContentSizeCategory.large, CGFloat(235)), (.extraExtraExtraLarge, 300)])
    func theQuestionKeepsItsIconAndRowOfAnswersAtNormalSizes(category: UIContentSizeCategory, width: CGFloat) throws {
        let (window, card) = try card(category, width: width)
        defer { window.isHidden = true }
        let buttons = all(UIButton.self, in: card)
        #expect(buttons.count == 2)
        #expect(Set(buttons.map { $0.convert($0.bounds, to: card).midY.rounded() }).count == 1, "side by side")
        #expect(all(UIImageView.self, in: card).contains { $0.image?.isSymbolImage == true && !$0.isHidden && $0.bounds.width > 0 })
    }

    /// The icon stays on its row and clear of the words.
    @Test(arguments: accessibility)
    func aSuggestionsIconKeepsToItsColumn(category: UIContentSizeCategory) throws {
        let window = window(category)
        defer { window.isHidden = true }
        let row = SuggestionRow()
        let browse = BrowseForMeRow()
        row.configure(.hint("A sentence"), index: 0)
        for (index, view) in [row, browse].enumerated() {
            view.translatesAutoresizingMaskIntoConstraints = false
            window.addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: window.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: window.trailingAnchor),
                view.topAnchor.constraint(equalTo: window.topAnchor, constant: CGFloat(index) * 300),
            ])
        }
        window.layoutIfNeeded()
        for view in [row, browse] as [UIView] {
            // Both show the binoculars, the widest symbol of the list, drawn centered.
            let icon = try #require(all(UIImageView.self, in: view).first)
            let drawn = icon.intrinsicContentSize.width
            let middle = icon.convert(icon.bounds, to: view).midX
            let words = try #require(all(UIStackView.self, in: view).first)
            #expect(drawn > 0 && middle - drawn / 2 >= 0, "\(type(of: view)): \(drawn) pt at \(middle)")
            #expect(middle + drawn / 2 < words.frame.minX, "\(type(of: view)): \(drawn) pt at \(middle), words at \(words.frame.minX)")
        }
    }

    @Test(arguments: accessibility, [CGFloat(375), 402])
    func thePageSheetsWordsStopShortOfTheChevron(category: UIContentSizeCategory, width: CGFloat) throws {
        let window = window(category, width: width)
        defer { window.isHidden = true }
        // The row's symbol keeps the grids' size in the app, whose own text size is the large one
        // (20 pt wide on the iPhone SE at the largest size). Here only the window's is, and the
        // symbol grew on its way into it, so a picture a little wider than the symbol stands in.
        let icon = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 20)).image { _ in }
        var model = PageSheetModel()
        model.rows = [.menu(UIMenu(
            title: "Site Settings", subtitle: "localhost", image: icon,
            identifier: .init("siteSettings"), children: [UIAction(title: "Zoom") { _ in }]
        ))]
        let sheet = PageSheetController { model }
        sheet.traitOverrides.preferredContentSizeCategory = category
        // The rows take their fonts from the current traits when the sheet is built.
        UITraitCollection(preferredContentSizeCategory: category).performAsCurrent {
            window.rootViewController = sheet
            window.layoutIfNeeded()
        }
        let button = try #require(all(UIButton.self, in: sheet.view).first { $0.titleLabel?.text == "Site Settings" })
        // A wrapped title settles on the button's second pass, as it does while the sheet arrives.
        button.setNeedsLayout()
        window.layoutIfNeeded()
        let mark = try #require(button.subviews.compactMap { $0 as? UIImageView }.first { $0.frame.maxX > button.bounds.width - 40 })
        let label = try #require(button.titleLabel)
        let words = label.convert(label.bounds, to: button)
        #expect(words.maxX + Spacing.s <= mark.frame.minX, "words to \(words.maxX), chevron from \(mark.frame.minX)")
        #expect(label.bounds.width + 0.5 >= widestWord("Site Settings", label.font), "no word breaks: label \(label.frame), button \(button.bounds)")
    }
}
#endif
