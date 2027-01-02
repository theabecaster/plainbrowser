#if canImport(UIKit)
import PerfSignposts
import QuickLook
import UIKit
import WebEngine

// MARK: - Calendar, contact and AR files from pages (docs/decisions.md, "Calendar, contact and AR files")

extension BrowserViewController {
    /// A calendar file, contact card or 3D model in the system's own sheet: Plain adds nothing itself. The engine saves the
    /// file as a download only when this can't be shown.
    public func download(_ download: Download, show content: SystemFileContent, done: @escaping () -> Void) -> Bool {
        guard view.window != nil else { return false }
        let watcher = SystemSheetWatcher(isPrivate: download.isPrivate) { [weak self] in
            done()
            // These sheets tell the browser nothing.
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
        // The sheet keeps its watcher: its delegates are weak.
        watcher.retain(by: sheet)
        sheet.presentationController?.delegate = watcher
        Signposts.signposter.emitEvent(Signposts.systemFileShow, "\(content.kind.rawValue, privacy: .public)")
        topPresenter.present(sheet, animated: true)
        // UIKit refused it (the screen is busy leaving): the file is saved instead.
        return sheet.presentingViewController != nil
    }
}

/// Dismisses a file's system sheet when it says it is finished and runs `done` once, whichever way it went.
class FileSheetWatcher: NSObject, UIAdaptivePresentationControllerDelegate {
    /// From a private tab: as the private tabs lock, the sheet goes where the locked screen does not cover it all.
    let isPrivate: Bool
    private var done: (() -> Void)?
    nonisolated(unsafe) private static var key: UInt8 = 0

    init(isPrivate: Bool, done: @escaping () -> Void) {
        self.isPrivate = isPrivate
        self.done = done
    }

    final func retain(by sheet: UIViewController) {
        objc_setAssociatedObject(sheet, &FileSheetWatcher.key, self, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    static func of(_ sheet: UIViewController) -> FileSheetWatcher? {
        objc_getAssociatedObject(sheet, &FileSheetWatcher.key) as? FileSheetWatcher
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        end()
    }

    final func finish(_ controller: UIViewController) {
        guard let presenter = controller.presentingViewController else { return end() }
        // Held until the dismissal ends, even when the sheet (which holds the watcher) goes first.
        presenter.dismiss(animated: true) { self.end() }
    }

    /// A dismissal the app asks for tells no delegate: whoever asks calls this.
    final func end() {
        let done = self.done
        self.done = nil
        done?()
    }
}

/// By selector where the framework is not linked.
private final class SystemSheetWatcher: FileSheetWatcher, QLPreviewControllerDelegate {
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
}

/// The file is the download's own, deleted when the preview closes.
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
