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
            #if DEBUG
            SheetDragTrace.body("room")
            #endif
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

/// A SwiftUI sheet presented from UIKit whose content ends at the keyboard's top, so a list in it
/// scrolls its focused field clear of the keyboard. A plain `UIHostingController` sheet gave the
/// report's list no room for the keyboard, and counted the keyboard twice in the Passport's
/// sign-in: SwiftUI shortened the page for it and also inset the scroll view by its whole height,
/// so the form thought 84 pt were left over a number pad on the iPhone 17 and scrolled Continue
/// with Apple under the header (final batch, 2026-12-06).
///
/// The room is set when the keyboard moves, with the keyboard's own animation, and never while the
/// sheet does: tied to `keyboardLayoutGuide`, the content's foot followed the keyboard's top in
/// the sheet's coordinates, so every frame of a drag (the sheet moving under a still keyboard, or
/// the keyboard following the finger) gave the page a new height and laid the whole form out again
/// (owner, 2026-12-09: the sign-in "stutters a bunch as I drag the dialog up and down with the
/// keyboard out"). Dragged, the content moves with the sheet as one picture, its foot behind the
/// keyboard; the keyboard going (or the drag ending it) gives the room back once.
///
/// SwiftUI's own keyboard room is off for the content (`KeyboardFree`, and `keyboardFittedPage()`
/// on each screen of a navigation stack in it, which takes its keyboard room on its own): that
/// room answers the keyboard's overlap with the view, none at rest but more with every frame the
/// sheet is dragged down behind a still keyboard. The sign-in's scroll view shrank and took a new
/// inset each frame, its `room` changed, its page and form ran their bodies, the heading stepped
/// aside and the form scrolled Continue with Apple away mid-drag (`SheetDragTrace`, 2026-12-09:
/// 58 room changes in a 41-frame drag, up to 250 ms of main-thread work in a frame).
class KeyboardFittingSheet<Content: View>: UIViewController {
    private let hosting: UIHostingController<KeyboardFree<Content>>
    /// The content's foot: the sheet's foot less the keyboard's room (`keyboardWillMove`).
    private var foot: NSLayoutConstraint?
    /// The keyboard's frame on the screen as it last came to rest, or is coming to rest; nil
    /// with no keyboard.
    private var keyboard: CGRect?
    /// The screen `keyboard` is on: the frame means nothing on another one.
    private weak var keyboardScreen: UIScreen?
    /// The window scene's geometry, watched for a window that moves over a still keyboard.
    private var sceneGeometry: NSKeyValueObservation?

    /// The room follows the keyboard live (`keyboardLayoutGuide`, with SwiftUI's own keyboard
    /// room on), as before 2026-12-09: the report sheet. With the room set at rest its note's last
    /// line sat under the keyboard's edge on the iPhone 17 (matrix, 2026-12-09: 6 runs of 6,
    /// whole on dev), and its page is a list, not a form laid out again for its room.
    private let followsKeyboardLive: Bool

    init(rootView: Content, followsKeyboardLive: Bool = false) {
        self.followsKeyboardLive = followsKeyboardLive
        hosting = UIHostingController(rootView: KeyboardFree(content: rootView, isOn: !followsKeyboardLive))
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
        // indicator's room); with one, to the keyboard's top (`keyboardWillMove`).
        let foot: NSLayoutConstraint
        if followsKeyboardLive {
            view.keyboardLayoutGuide.usesBottomSafeArea = false
            foot = hosting.view.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor)
        } else {
            foot = hosting.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
            self.foot = foot
        }
        NSLayoutConstraint.activate([
            hosting.view.topAnchor.constraint(equalTo: view.topAnchor),
            hosting.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hosting.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            foot,
        ])
        hosting.didMove(toParent: self)
        // The view already ends at the keyboard: SwiftUI makes no second room for it.
        hosting.safeAreaRegions = .container
        // Once the keyboard is up (or a field of the sheet takes it while it is), the focused
        // field scrolls clear of it. The list's own scroll to the field (`revealsAboveKeyboard`)
        // left the report's note under the keyboard on the iPhone SE (final batch, 2026-12-06).
        // Selector observers: the center drops them with the sheet.
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(keyboardWillMove(_:)), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        center.addObserver(self, selector: #selector(keyboardDidMove(_:)), name: UIResponder.keyboardDidChangeFrameNotification, object: nil)
        center.addObserver(self, selector: #selector(revealFocusedField), name: UIResponder.keyboardDidShowNotification, object: nil)
        center.addObserver(self, selector: #selector(fieldBegan), name: UITextView.textDidBeginEditingNotification, object: nil)
        center.addObserver(self, selector: #selector(fieldBegan), name: UITextField.textDidBeginEditingNotification, object: nil)
        // A note that wraps to another line grows under the keyboard: it follows the growth.
        center.addObserver(self, selector: #selector(fieldGrew), name: UITextView.textDidChangeNotification, object: nil)
    }

    /// The keyboard is about to move (rise, go, change height, or settle after a drag): the content
    /// takes its new room in the keyboard's own animation, once.
    @objc private func keyboardWillMove(_ note: Notification) {
        guard isOnThisScreen(note) else { return }
        keep(note)
        let room = keyboardRoom()
        guard let foot, abs(foot.constant + room) > 0.5 else { return }
        let info = note.userInfo
        let duration = (info?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0
        let curve = (info?[UIResponder.keyboardAnimationCurveUserInfoKey] as? Int) ?? UIView.AnimationCurve.easeInOut.rawValue
        guard duration > 0, view.window != nil else {
            foot.constant = -room
            return
        }
        // The keyboard's own curve (7, the system's keyboard curve), so the content's foot and the
        // keyboard's top move as one.
        UIView.animate(withDuration: duration, delay: 0, options: UIView.AnimationOptions(rawValue: UInt(curve) << 16)) {
            foot.constant = -room
            self.view.layoutIfNeeded()
        }
    }

    /// The keyboard came to rest: the room again, in case the sheet itself moved for it (a form
    /// sheet rises over the keyboard on a wide screen); then the focused field into view.
    @objc private func keyboardDidMove(_ note: Notification) {
        guard isOnThisScreen(note) else { return }
        keep(note)
        // Gone below the screen: no keyboard, so a window that moves later has nothing to refit.
        if let keyboard, let screen = view.window?.windowScene?.screen, keyboard.minY >= screen.bounds.maxY - 1 {
            self.keyboard = nil
        }
        refit()
    }

    /// The room for the keyboard where the sheet stands now, laid out at once, then the focused
    /// field into view against that layout (not the one before it, even when the room was set
    /// already and its layout is still to come). Only at rest: when the keyboard settles, after a
    /// turn or fold, when a window moves or resizes over the keyboard; never for a sheet's drag.
    private func refit() {
        let room = keyboardRoom()
        if let foot, abs(foot.constant + room) > 0.5 {
            foot.constant = -room
        }
        view.layoutIfNeeded()
        revealFocusedField()
    }

    override func viewWillTransition(to size: CGSize, with coordinator: any UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        // A turn or a fold: the room for the keyboard where the sheet lands.
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in self?.refit() }
    }

    /// A keyboard notification for the screen this sheet shows on (its object is the keyboard's
    /// screen). Another display's keyboard, with a window of Plain there too, is not this sheet's.
    private func isOnThisScreen(_ note: Notification) -> Bool {
        guard let screen = note.object as? UIScreen, let own = view.window?.windowScene?.screen else { return true }
        return screen === own
    }

    /// The notification's keyboard frame and the screen it is on.
    private func keep(_ note: Notification) {
        keyboard = Self.keyboardFrame(note)
        keyboardScreen = note.object as? UIScreen ?? view.window?.windowScene?.screen
    }

    /// The keyboard's frame on the screen, from a keyboard notification.
    private static func keyboardFrame(_ note: Notification) -> CGRect? {
        guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect, !frame.isEmpty else { return nil }
        return frame
    }

    /// How much of the sheet's foot the keyboard covers, where the sheet stands now. None when the
    /// keyboard is off the screen or not docked at its foot (a floating or split keyboard on an
    /// iPad, which `keyboardLayoutGuide` does not follow either by default).
    private func keyboardRoom() -> CGFloat {
        guard let keyboard, let screen = view.window?.windowScene?.screen else { return 0 }
        // The window went to another display: that keyboard is not over this sheet.
        if let keyboardScreen, keyboardScreen !== screen { return 0 }
        guard keyboard.minY < screen.bounds.maxY, keyboard.maxY >= screen.bounds.maxY - 1 else { return 0 }
        let top = view.convert(keyboard, from: screen.coordinateSpace).minY
        return min(view.bounds.height, max(0, view.bounds.maxY - top))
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

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // A keyboard that moved while the sheet was on its way in: its room where the sheet stands.
        if let foot, abs(foot.constant + keyboardRoom()) > 0.5 { foot.constant = -keyboardRoom() }
        // A window moved or resized over a still keyboard (Stage Manager): no keyboard
        // notification and no size change come, so the scene's geometry says it.
        if sceneGeometry == nil, let scene = view.window?.windowScene {
            sceneGeometry = scene.observe(\.effectiveGeometry) { [weak self] _, _ in
                MainActor.assumeIsolated {
                    guard let self, self.keyboard != nil else { return }
                    self.refit()
                }
            }
        }
        #if DEBUG
        SheetDragTrace.attach(sheet: self, content: hosting.view)
        #endif
    }

    #if DEBUG
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed { SheetDragTrace.detach(sheet: self) }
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

/// A `KeyboardFittingSheet`'s content with no keyboard room of SwiftUI's own: the sheet's foot
/// already ends at the keyboard.
struct KeyboardFree<Content: View>: View {
    let content: Content
    var isOn = true

    var body: some View {
        content
            .ignoresSafeArea(isOn ? .keyboard : [])
            .environment(\.inKeyboardFittingSheet, isOn)
    }
}

extension EnvironmentValues {
    /// The view is in a `KeyboardFittingSheet` whose foot already ends at the keyboard and
    /// whose content takes no keyboard room of SwiftUI's own.
    @Entry var inKeyboardFittingSheet = false
}

extension View {
    /// A screen of a navigation stack takes the keyboard's room on its own: in a
    /// `KeyboardFittingSheet` it takes none, as the sheet's own content does (`KeyboardFree`).
    /// Put it on the stack's root content and on each destination.
    func keyboardFittedPage() -> some View {
        modifier(KeyboardFittedPage())
    }
}

private struct KeyboardFittedPage: ViewModifier {
    @Environment(\.inKeyboardFittingSheet) private var fitted

    func body(content: Content) -> some View {
        content.ignoresSafeArea(fitted ? .keyboard : [], edges: .bottom)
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
