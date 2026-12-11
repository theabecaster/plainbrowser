import BrowserCore
import Foundation

/// Import from Another Browser's system side (docs/research/import.md).
enum BrowserDataImport {
    /// The system's import sheet (BrowserKit) works only for an app with the browser entitlement:
    /// the TestFlight app, not Plain Dev (`WebBrowserEntitlement`). Elsewhere the screen offers
    /// Safari's export and the file picker.
    static var isAvailable: Bool {
        #if DEBUG
        // UI tests and captures of Plain Dev's screen in a build that has the entitlement.
        if ProcessInfo.processInfo.arguments.contains("-PlainImportWithoutSystemSheet") { return false }
        #endif
        return WebBrowserEntitlement.isPresent
    }
    /// User-defaults key: the start screen's Import offer retired (an import ran, or the profile
    /// kept something once), so it never comes back, not even after a clear.
    static let offerRetiredKey = "importOfferRetired"
}

#if canImport(UIKit)
import BrowserImport
import BrowserKit
import FeatureUI
import PerfSignposts
import SafariServices
import Storage
import UIKit
import UniformTypeIdentifiers

/// The window's import plumbing: the file picker's delegate and the stream the system's import
/// delivers.
final class ImportUI: NSObject, UIDocumentPickerDelegate {
    weak var model: ImportModel?
    /// The system's import stream being read; one at a time.
    var receiving: Task<Void, Never>?

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        Signposts.signposter.emitEvent(Signposts.importChoose, "picked \(urls.count)")
        model?.read(urls)
    }

    // Cancelling the picker is silent: the screen stays as it was.
    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {}
}

extension BrowserViewController {
    func wireImport() {
        sheets.importDestination = { [weak self] in
            guard let self else { return .init(profileName: nil, fromPrivateWindow: false) }
            let tabs = session.tabs
            let name = tabs.profiles.count > 1 ? tabs.store.profile(tabs.activeProfile)?.name : nil
            return .init(profileName: name, fromPrivateWindow: showsPrivateMode)
        }
        sheets.prepareImport = { [weak self] model in
            guard let self else { return }
            importUI.model = model
            model.chooseFiles = { [weak self] in self?.chooseImportFiles() }
            model.chooseFromBrowser = { [weak self] in self?.chooseImportBrowser() }
            model.openSafariExport = { [weak self] in self?.openSafariExport() }
            // Read again while the sheet still covers the start screen: its Import offer leaves
            // behind the sheet, not after it closes.
            model.didImport = { [weak self] result in if result.added > 0 { self?.refreshFocusContent() } }
        }
    }

    /// Import as a sheet of its own: from the start screen, the empty Favorites sheet, the
    /// system's import. Over another sheet, that one closes first.
    func showImport(source: String) {
        Signposts.signposter.emitEvent(Signposts.importChoose, "\(source)")
        let open = { [weak self] in
            guard let self else { return }
            if isEditingAddress { endEditing() }
            present(sheets.importSheet { [weak self] in self?.closeSheet() }, signpost: Signposts.importChoose)
        }
        if presentedViewController != nil { closeSheet(then: open) } else { open() }
    }

    // MARK: The start screen's offer

    /// The start screen offers Import while the window's regular profile keeps nothing yet, until
    /// it is retired (`BrowserDataImport.offerRetiredKey`).
    var offersImport: Bool {
        focusUI.contentLoaded && focusUI.content.keepsNothing && !showsPrivateMode
            && !TestIsolation.defaults.bool(forKey: BrowserDataImport.offerRetiredKey)
    }

    /// What the profile keeps changed (or was read the first time): the offer may come or go. It
    /// retires for good the first time the profile keeps something.
    func importOfferChanged() {
        if focusUI.contentLoaded, !focusUI.content.keepsNothing { retireImportOffer() }
        updateButtons()
    }

    private func retireImportOffer() {
        guard !TestIsolation.defaults.bool(forKey: BrowserDataImport.offerRetiredKey) else { return }
        TestIsolation.defaults.set(true, forKey: BrowserDataImport.offerRetiredKey)
    }

    // MARK: Choosing

    /// The top of what is presented: the picker and the system's sheets go over the import screen.
    private var importPresenter: UIViewController {
        var top: UIViewController = self
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }

    private func chooseImportFiles() {
        #if DEBUG
        // UI tests: a synthetic file stands in for the picker (`ImportFixture`).
        if ProcessInfo.processInfo.arguments.contains("-PlainImportFixture") {
            if let files = try? ImportFixture.write() { importUI.model?.read(files) }
            return
        }
        #endif
        Signposts.signposter.emitEvent(Signposts.importChoose, "files")
        // A copy: the system downloads the file and hands Plain its own, so nothing waits on
        // another app's storage; the model deletes the copies once read.
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.zip, .html, .json], asCopy: true)
        picker.allowsMultipleSelection = true
        picker.delegate = importUI
        importPresenter.present(picker, animated: true)
    }

    /// The system's import sheet: another browser on the device, or "from files" (the picker).
    /// Cancelling it is silent; a failure falls back to the picker.
    private func chooseImportBrowser() {
        #if DEBUG
        // UI tests: the synthetic file, as if picked through the system's sheet.
        if ProcessInfo.processInfo.arguments.contains("-PlainImportFixture") { return chooseImportFiles() }
        #endif
        Signposts.signposter.emitEvent(Signposts.importChoose, "browser")
        guard let scene = view.window?.windowScene else { return chooseImportFiles() }
        let manager = BEBrowserDataImportManager(scene: scene)
        Task { [weak self] in
            do {
                let options = try await manager.requestImport(for: BEImportMetadata(supportForImportFromFiles: true))
                // Otherwise the system opens the other browser, then brings its data back to Plain
                // as a launch activity (`receiveBrowserData(token:)`).
                if options.importFromFiles { self?.chooseImportFiles() }
            } catch {
                guard !Self.isCancel(error) else { return }
                self?.chooseImportFiles()
            }
        }
    }

    private static func isCancel(_ error: any Error) -> Bool {
        let error = error as NSError
        return error.code == NSUserCancelledError || (error.domain == NSCocoaErrorDomain && error.code == CocoaError.userCancelled.rawValue)
            || error is CancellationError
    }

    /// Safari's Export Browsing Data in Settings.
    private func openSafariExport() {
        Signposts.signposter.emitEvent(Signposts.importChoose, "safariExport")
        Task { [weak self] in
            do {
                try await SFSafariSettings.openExportBrowsingDataSettings()
            } catch {
                self?.importUI.model?.reportSafariExportUnavailable()
            }
        }
    }

    // MARK: The system's import

    /// Another browser's data, which the system delivers after the person picked Plain in an
    /// import sheet: read off the main thread into the import screen, which waits for Import.
    public func receiveBrowserData(token: UUID) {
        guard importUI.receiving == nil else {
            importUI.model?.reportBusy()
            return
        }
        showImport(source: "system")
        guard let scene = view.window?.windowScene else { return }
        let manager = BEBrowserDataImportManager(scene: scene)
        let stream = manager.importBrowserData(token: token)
        importUI.receiving = Task { [weak self] in
            let collected = await Self.collect(stream)
            guard let self else { return }
            importUI.receiving = nil
            let model = importUI.model ?? sheets.makeImportModel()
            if let contents = collected { model?.receive(contents) } else { model?.receiveFailed() }
        }
    }

    @concurrent
    private static func collect(_ stream: AsyncThrowingStream<BEBrowserData, any Error>) async -> ImportContents? {
        var collector = ImportCollector()
        do {
            for try await item in stream {
                guard !collector.isFull else { break }
                switch item {
                case let bookmark as BEBrowserDataBookmark:
                    collector.addBookmark(url: bookmark.isFolder ? nil : bookmark.url, title: bookmark.title)
                case let visit as BEBrowserDataHistoryVisit:
                    collector.addVisit(
                        url: visit.url, title: visit.title, date: visit.dateOfLastVisit, count: Int(visit.visitCount),
                        loaded: visit.loadedSuccessfully, redirectsOnward: visit.redirectDestinationURL != nil
                    )
                case let item as BEBrowserDataReadingListItem:
                    collector.addReadingItem(url: item.url, title: item.title, lastVisit: item.dateOfLastVisit)
                default:
                    // Extensions: Plain has none to install.
                    continue
                }
            }
        } catch {
            return nil
        }
        return collector.contents()
    }
}
#endif
