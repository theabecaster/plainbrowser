#if os(iOS)
import BrowserCore
import DesignSystem
import SwiftUI
import UIKit

// Keeping a field in view with the keyboard up (docs/ui-reference.md, "Forms with the keyboard
// up"). SwiftUI scrolls a focused field into view by itself only when it can tell where the field
// is: a growing multi-line field in a List, or a field in a sheet the keyboard rises over, can end
// up under the keys (the report's note on the iPhone SE, 2026-12-05). These scroll the field (and
// what belongs under it) clear of the keyboard once it has risen, from the scroll view's own room.

extension View {
    /// The scroll view's visible height: its container less its insets, the keyboard's among
    /// them. A GeometryReader around a scroll view in a sheet kept its full height with the
    /// keyboard up (the Passport sheet on the iPhone SE), so the scroll view says it.
    func visibleRoom(_ room: Binding<CGFloat>) -> some View {
        onScrollGeometryChange(for: CGFloat.self) { geometry in
            max(0, geometry.containerSize.height - geometry.contentInsets.top - geometry.contentInsets.bottom)
        } action: { _, height in
            room.wrappedValue = height
        }
    }

    /// When `focused` turns true, and as `growth` changes while it stays true (the text wrapping
    /// to another line), scrolls `target` to `anchor` in `scroll` once the keyboard has risen.
    /// `.top` keeps what follows the field (its line, the next controls) in view as well.
    func revealsAboveKeyboard<ID: Hashable, Growth: Equatable>(
        _ target: ID, in scroll: ScrollViewProxy, anchor: UnitPoint = .top, when focused: Bool, growth: Growth
    ) -> some View {
        modifier(KeyboardReveal(target: target, scroll: scroll, anchor: anchor, focused: focused, growth: growth))
    }
}

private struct KeyboardReveal<ID: Hashable, Growth: Equatable>: ViewModifier {
    let target: ID
    let scroll: ScrollViewProxy
    let anchor: UnitPoint
    let focused: Bool
    let growth: Growth
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The scroll waiting for the keyboard: a newer one replaces it; losing focus cancels it.
    @State private var pending: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .onChange(of: focused) { _, focused in
                guard focused else {
                    pending?.cancel()
                    return
                }
                reveal(after: FixedChoices.passportKeyboardSettle)
            }
            .onChange(of: growth) {
                // The text wrapped to another line, or the field just took the keyboard: after the
                // keyboard's rise either way, so a scroll for the growth never runs ahead of it.
                guard focused else { return }
                reveal(after: FixedChoices.passportKeyboardSettle)
            }
    }

    private func reveal(after delay: TimeInterval) {
        let target = target, scroll = scroll, anchor = anchor
        let animation = reduceMotion ? Animation.easeInOut(duration: 0.2) : Motion.reveal
        pending?.cancel()
        pending = Task { @MainActor in
            // After the keyboard's own rise, so the room it leaves is known.
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled else { return }
            withAnimation(animation) { scroll.scrollTo(target, anchor: anchor) }
        }
    }
}

/// A SwiftUI sheet presented from UIKit whose content ends at the keyboard's top
/// (`keyboardLayoutGuide`), so a list in it scrolls its focused field clear of the keyboard. A
/// plain `UIHostingController` sheet gave the report's list no room for the keyboard, and counted
/// the keyboard twice in the Passport's sign-in: SwiftUI shortened the page for it and also inset
/// the scroll view by its whole height, so the form thought 84 pt were left over a number pad on
/// the iPhone 17 and scrolled Continue with Apple under the header (final batch, 2026-12-06).
class KeyboardFittingSheet<Content: View>: UIViewController {
    private let hosting: UIHostingController<Content>

    init(rootView: Content) {
        hosting = UIHostingController(rootView: rootView)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        // The sheet's paper behind the keyboard while it moves.
        Paper.apply(to: view)
        addChild(hosting)
        // Clear, so the paper is all there is behind the content: the hosting view's own white
        // showed as a block at the foot of a leaving Passport sheet (design lead, 2026-12-08).
        hosting.view.backgroundColor = .clear
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hosting.view)
        // With no keyboard the content runs to the sheet's foot (SwiftUI keeps the home
        // indicator's room); with one, to the keyboard's top.
        view.keyboardLayoutGuide.usesBottomSafeArea = false
        NSLayoutConstraint.activate([
            hosting.view.topAnchor.constraint(equalTo: view.topAnchor),
            hosting.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hosting.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            hosting.view.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
        ])
        hosting.didMove(toParent: self)
        // The view already ends at the keyboard: SwiftUI makes no second room for it.
        hosting.safeAreaRegions = .container
        // Once the keyboard is up (or a field of the sheet takes it while it is), the focused
        // field scrolls clear of it. The list's own scroll to the field (`revealsAboveKeyboard`)
        // left the report's note under the keyboard on the iPhone SE (final batch, 2026-12-06).
        // Selector observers: the center drops them with the sheet.
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(revealFocusedField), name: UIResponder.keyboardDidShowNotification, object: nil)
        center.addObserver(self, selector: #selector(revealFocusedField), name: UIResponder.keyboardDidChangeFrameNotification, object: nil)
        center.addObserver(self, selector: #selector(fieldBegan), name: UITextView.textDidBeginEditingNotification, object: nil)
        center.addObserver(self, selector: #selector(fieldBegan), name: UITextField.textDidBeginEditingNotification, object: nil)
        // A note that wraps to another line grows under the keyboard: it follows the growth.
        center.addObserver(self, selector: #selector(fieldGrew), name: UITextView.textDidChangeNotification, object: nil)
    }

    /// After the field's own layout for the new line.
    @objc private func fieldGrew() {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            self?.revealFocusedField()
        }
    }

    /// A field began editing with the keyboard already up: no keyboard notification follows.
    @objc private func fieldBegan() {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(FixedChoices.passportKeyboardSettle))
            self?.revealFocusedField()
        }
    }

    /// Scrolls the sheet's focused field, with a little room around it, into the part of its
    /// scroll view the keyboard leaves. Only this sheet's own field, and only when it is hidden.
    @objc private func revealFocusedField() {
        guard presentedViewController == nil, let field = view.firstResponderView, field.isDescendant(of: view) else { return }
        var ancestor = field.superview
        while let view = ancestor, !(view is UIScrollView) || view === field { ancestor = view.superview }
        guard let scroll = ancestor as? UIScrollView else { return }
        let rect = field.convert(field.bounds, to: scroll)
        let visible = scroll.bounds.inset(by: scroll.adjustedContentInset)
        guard !visible.contains(rect) else { return }
        // Hidden: it comes up with a little room around it.
        scroll.scrollRectToVisible(rect.insetBy(dx: 0, dy: -Spacing.m), animated: !UIAccessibility.isReduceMotionEnabled)
    }

    #if DEBUG
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        SheetDragTrace.attach(sheet: self, content: hosting.view)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        SheetDragTrace.layout()
    }
    #endif

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // A keyboard left up by the screen underneath (a chat's composer, the search field) would
        // cover the sheet's foot with no field of its own to scroll to: it goes as the sheet
        // comes, and the sheet's own field brings it back where it is needed.
        presentingViewController?.view.window?.endEditing(true)
    }
}

/// A page sheet with a medium detent that opens to its large one when a field in it takes the
/// keyboard: at an accessibility text size the group's name sat under the keyboard in the half
/// sheet (Info, the Duo's outer screen, 2026-12-05).
final class KeyboardExpandingSheet<Content: View>: UIHostingController<Content> {
    override func viewDidLoad() {
        super.viewDidLoad()
        // A selector observer: the center drops it with the sheet, nothing to remove by hand.
        NotificationCenter.default.addObserver(
            self, selector: #selector(keyboardWillShow), name: UIResponder.keyboardWillShowNotification, object: nil
        )
    }

    @objc private func keyboardWillShow() { expand() }

    private func expand() {
        // Only for this sheet's own field, and only while it is the top sheet.
        guard presentedViewController == nil, let responder = view.window?.firstResponderView, responder.isDescendant(of: view),
              let sheet = sheetPresentationController, sheet.detents.contains(where: { $0.identifier == .large }),
              sheet.selectedDetentIdentifier != .large else { return }
        sheet.animateChanges { sheet.selectedDetentIdentifier = .large }
    }
}

private extension UIView {
    /// The view that holds the keyboard focus in this view's hierarchy.
    var firstResponderView: UIView? {
        if isFirstResponder { return self }
        for subview in subviews {
            if let found = subview.firstResponderView { return found }
        }
        return nil
    }
}

/// Whether the field with the keyboard holds text still being composed (marked text, as in
/// Japanese or Chinese input): its Return confirms the text, so a hardware Return that would
/// post or send leaves it to the text system. SwiftUI's fields don't say; the first responder does.
@MainActor enum KeyboardComposition {
    static var isComposing: Bool {
        (firstResponder as? UITextInput)?.markedTextRange != nil
    }

    /// A new line at the cursor of the field with the keyboard (Shift-Return in a composer).
    static func insertNewLine() {
        (firstResponder as? UIKeyInput)?.insertText("\n")
    }

    private static var firstResponder: UIResponder? {
        let finder = FirstResponderFinder()
        UIApplication.shared.sendAction(#selector(UIResponder.plainReportFirstResponder(_:)), to: nil, from: finder, for: nil)
        return finder.responder
    }
}

private final class FirstResponderFinder: NSObject {
    weak var responder: UIResponder?
}

extension UIResponder {
    @objc fileprivate func plainReportFirstResponder(_ sender: Any?) {
        (sender as? FirstResponderFinder)?.responder = self
    }
}
#endif
