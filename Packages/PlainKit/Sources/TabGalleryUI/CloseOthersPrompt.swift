#if canImport(UIKit)
import BrowserCore
import DesignSystem
import UIKit

/// Close Other Tabs' item and question, one for every surface that offers it (docs/state-rules.md,
/// "Closing a tab").
@MainActor
public enum CloseOthersPrompt {
    /// The menu item, or nil when there is nothing else to close (`count` 0). `ask` runs on a pick.
    public static func action(count: Int, isPrivate: Bool, ask: @escaping () -> Void) -> UIAction? {
        guard count > 0 else { return nil }
        let action = UIAction(
            title: CloseOthersWording.title(count: count, isPrivate: isPrivate),
            image: UIImage(systemName: "xmark.rectangle"), attributes: .destructive
        ) { _ in ask() }
        action.accessibilityIdentifier = "menu.closeOtherTabs"
        return action
    }

    /// Closes at once when it would close one tab; with more, asks first with the count, from
    /// `source`, or over its middle where there is no room beside it.
    /// The haptic comes with the destructive choice, never with the question.
    public static func confirm(
        count: Int, isPrivate: Bool, from presenter: UIViewController, source: UIView?, sourceItem: (any UIPopoverPresentationControllerSourceItem)? = nil,
        close: @escaping () -> Void
    ) {
        guard count > 0 else { return }
        guard CloseOthersWording.asks(count: count) else {
            Haptic.close.play()
            close()
            return
        }
        guard presenter.presentedViewController == nil else { return }
        let sheet = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
        let button = UIAlertAction(title: CloseOthersWording.title(count: count, isPrivate: isPrivate), style: .destructive) { _ in
            Haptic.close.play()
            close()
        }
        button.accessibilityIdentifier = "confirm.closeOtherTabs"
        sheet.addAction(button)
        sheet.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        if let popover = sheet.popoverPresentationController {
            if let sourceItem {
                popover.sourceItem = sourceItem
            } else {
                popover.sourceView = source ?? presenter.view
                if source == nil {
                    popover.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 0, height: 0)
                    popover.permittedArrowDirections = []
                }
            }
            if let window = presenter.view.window, let frame = (sourceItem ?? source)?.frame(in: window),
               let middle = middle(
                   of: frame, in: window.bounds.inset(by: window.safeAreaInsets),
                   height: sheet.view.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).height
               ) {
                // In the source itself where it is a view, so it moves with it as the window turns.
                let holder: UIView = (sourceItem ?? source) as? UIView ?? presenter.view
                popover.sourceView = holder
                popover.sourceRect = holder.convert(middle, from: window)
            }
        }
        presenter.present(sheet, animated: true)
    }

    /// What a popover's arrow takes of the room beside its source.
    static let arrow: CGFloat = 13

    /// Where a question `height` tall points so that it shows whole: the middle of what `room` shows
    /// of its source, and so over it. Nil where it has room above or below the source.
    static func middle(of source: CGRect, in room: CGRect, height: CGFloat) -> CGRect? {
        let needed = height + arrow, shown = source.intersection(room)
        guard !shown.isEmpty, source.minY - room.minY < needed, room.maxY - source.maxY < needed else { return nil }
        return CGRect(x: shown.midX, y: shown.midY, width: 0, height: 0)
    }
}
#endif
