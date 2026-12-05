#if os(iOS)
import BrowserCore
import SwiftUI
import UIKit

extension View {
    /// Marks a sheet's root view as one of Plain's places (docs/research/lobby-music.md): the
    /// lobby music may play while the sheet is in front at its full size, and its header shows
    /// the music's glyph before Done. Put it on the sheet's outermost view, outside any
    /// `NavigationStack`, so the pages pushed inside are the same place.
    ///
    /// The same screen shown another way (a side pane beside a page, a popover, a medium detent)
    /// is not a place: a page shows beside it, so it stays quiet and has no glyph.
    ///
    /// Nil while the sheet is not a place (Passport during sign-up, which has the intro's
    /// score): the place comes and goes with the value, and the view under it keeps its identity.
    public func lobbyPlace(_ place: LobbyPlace?) -> some View {
        modifier(LobbyPlaceModifier(place: place))
    }
}

extension EnvironmentValues {
    /// The place this view is part of, once its sheet is known to be one: its header keeps room
    /// for the music's glyph.
    @Entry var lobbyPlace: LobbyPlace?
}

private struct LobbyPlaceModifier: ViewModifier {
    let place: LobbyPlace?
    /// Whether the sheet qualifies (full size, a page dimmed behind it): known once it shows.
    @State private var isPlace = false

    func body(content: Content) -> some View {
        content
            .environment(\.lobbyPlace, isPlace ? place : nil)
            .background {
                if let place {
                    LobbyProbe(place: place, isPlace: $isPlace)
                        .frame(width: 0, height: 0)
                        .accessibilityHidden(true)
                }
            }
    }
}

/// A child view controller with nothing to show: UIKit tells it the moments SwiftUI does not
/// (a dismissal starting, by Done or by the swipe's first movement, and a cancelled swipe).
private struct LobbyProbe: UIViewControllerRepresentable {
    let place: LobbyPlace
    @Binding var isPlace: Bool

    func makeUIViewController(context: Context) -> LobbyProbeController {
        LobbyProbeController(place: place) { isPlace = $0 }
    }

    func updateUIViewController(_ controller: LobbyProbeController, context: Context) {}
}

final class LobbyProbeController: UIViewController {
    private let place: LobbyPlace
    private let qualified: (Bool) -> Void
    /// A dismissal took the place out of front; if it is cancelled the music rejoins at once.
    private var leftForDismissal = false

    init(place: LobbyPlace, qualified: @escaping (Bool) -> Void) {
        self.place = place
        self.qualified = qualified
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func loadView() {
        view = UIView()
        view.isUserInteractionEnabled = false
        view.isHidden = true
    }

    /// The controller that was presented: the top of this one's parents.
    private var presented: UIViewController {
        var top: UIViewController = self
        while let parent = top.parent { top = parent }
        return top
    }

    /// A full sheet over a dimmed page (owner decision 1). Not a side pane or any other embedded
    /// use (never presented), a popover, or a sheet resting at a medium detent: a page shows
    /// beside those.
    static func isFullSheet(
        isPresented: Bool, style: UIModalPresentationStyle, detents: [UISheetPresentationController.Detent.Identifier],
        selected: UISheetPresentationController.Detent.Identifier?
    ) -> Bool {
        guard isPresented else { return false }
        switch style {
        case .formSheet, .pageSheet:
            // No detents given is the system's one large detent.
            guard !detents.isEmpty else { return true }
            return (selected ?? detents.first) == .large
        case .fullScreen, .overFullScreen:
            return true
        default:
            return false
        }
    }

    private var isFullSheet: Bool {
        let top = presented
        let sheet = top.sheetPresentationController
        return Self.isFullSheet(
            isPresented: top.presentingViewController != nil, style: top.modalPresentationStyle,
            detents: sheet?.detents.map(\.identifier) ?? [], selected: sheet?.selectedDetentIdentifier
        )
    }

    private var key: AnyHashable { AnyHashable(ObjectIdentifier(self)) }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // Where lobby music does not exist (an isolated test run without its flags), no header
        // keeps room for a glyph that can never show.
        let full = isFullSheet && LobbyMusic.shared.isEnabled
        qualified(full)
        guard full else { return }
        LobbyMusic.shared.enter(place, key: key, window: view.window, cancelledDismissal: leftForDismissal)
        leftForDismissal = false
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // The dismissal's start: Done, a row that opens a page, the swipe's first movement.
        leftForDismissal = presented.isBeingDismissed
        LobbyMusic.existing?.leave(key: key)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        LobbyMusic.existing?.leave(key: key)
    }
}
#endif
