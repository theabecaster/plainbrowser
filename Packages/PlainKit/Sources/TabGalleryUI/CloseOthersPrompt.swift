#if canImport(UIKit)
import BrowserCore
import DesignSystem
import UIKit

/// Close Other Tabs' item and question, one for every surface that offers it (the tabs menu, a
/// card's, a strip tab's, a sidebar row's and a split entry's menu; docs/state-rules.md, "Closing
/// a tab"). The words are `CloseOthersWording`'s, in Close All's style.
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
    /// `source` (an action sheet; a popover on a wide screen), as Close All does (owner D8). The
    /// haptic comes with the destructive choice, never with the question (ui-reference, Haptics).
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
        }
        presenter.present(sheet, animated: true)
    }
}
#endif
