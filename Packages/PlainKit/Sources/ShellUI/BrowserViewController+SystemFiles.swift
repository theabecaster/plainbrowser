#if canImport(UIKit)
import PerfSignposts
import QuickLook
import UIKit
import WebEngine

// MARK: - Calendar, contact and AR files from pages (docs/decisions.md, "Calendar, contact and AR files")

extension BrowserViewController {
    /// A page's calendar file, contact card or 3D model: the system's own sheet, as Safari shows
    /// it, over whatever is on screen. The person adds the event or the contact there, or cancels;
    /// Plain adds nothing. The engine saves the file as a download only when this can't be shown.
    public func download(_ download: Download, show content: SystemFileContent, done: @escaping () -> Void) -> Bool {
        // No window (the scene is going): the file is saved as a download instead.
        guard view.window != nil else { return false }
        let watcher = SystemSheetWatcher { [weak self] in
            done()
            // What waited behind it: these sheets tell the browser nothing.
            self?.showPendingToast()
        }
        let sheet: UIViewController
        switch content {
        case .calendarEvent(let draft):
            // EventKitUI's own sheet, made by name: EventKit is loaded by then and never linked.
            guard let controller = CalendarKit.addSheet(for: draft, delegate: watcher) else { return false }
            sheet = controller
        case .contact(let contact):
            guard let controller = ContactsKit.newContactSheet(for: contact, delegate: watcher) else { return false }
            sheet = controller
        case .arModel(let file):
            sheet = ModelPreviewController(file: file, watcher: watcher)
        }
        // The sheet keeps its watcher (its delegates are weak), and a swipe down ends it too.
        watcher.retain(by: sheet)
        sheet.presentationController?.delegate = watcher
        Signposts.signposter.emitEvent(Signposts.systemFileShow, "\(content.kind.rawValue, privacy: .public)")
        topPresenter.present(sheet, animated: true)
        // UIKit refused it (the screen is busy leaving): the file is saved instead.
        return sheet.presentingViewController != nil
    }
}

/// Dismisses a system sheet when it says it is finished (Add, Done or Cancel) and runs `done` once,
/// whichever way it went. The delegate of EventKitUI's sheet
/// (`eventEditViewController:didCompleteWithAction:`), ContactsUI's
/// (`contactViewController:didCompleteWithContact:`), Quick Look's and the presentation's, by
/// selector where the framework is not linked.
private final class SystemSheetWatcher: NSObject, UIAdaptivePresentationControllerDelegate, QLPreviewControllerDelegate {
    private var done: (() -> Void)?
    nonisolated(unsafe) private static var key: UInt8 = 0

    init(done: @escaping () -> Void) {
        self.done = done
    }

    func retain(by sheet: UIViewController) {
        objc_setAssociatedObject(sheet, &Self.key, self, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    @objc(eventEditViewController:didCompleteWithAction:)
    func eventEditViewController(_ controller: UIViewController, didCompleteWith action: Int) {
        finish(controller)
    }

    @objc(contactViewController:didCompleteWithContact:)
    func contactViewController(_ controller: UIViewController, didCompleteWith contact: NSObject?) {
        finish(controller.navigationController ?? controller)
    }

    nonisolated func previewControllerDidDismiss(_ controller: QLPreviewController) {
        MainActor.assumeIsolated { end() }
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        end()
    }

    func finish(_ controller: UIViewController) {
        guard let presenter = controller.presentingViewController else { return end() }
        // Held until the dismissal ends, even when the sheet (which holds the watcher) goes first.
        presenter.dismiss(animated: true) { self.end() }
    }

    private func end() {
        let done = self.done
        self.done = nil
        done?()
    }
}

/// AR Quick Look for a model a page sent: Quick Look shows a `.usdz` or `.reality` file in AR, or
/// as an object where the device has no AR. The file is the download's own, deleted when it closes.
private final class ModelPreviewController: QLPreviewController, QLPreviewControllerDataSource {
    nonisolated private let file: URL

    init(file: URL, watcher: SystemSheetWatcher) {
        self.file = file
        super.init(nibName: nil, bundle: nil)
        dataSource = self
        delegate = watcher
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

    nonisolated func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
        file as NSURL
    }
}

#endif
