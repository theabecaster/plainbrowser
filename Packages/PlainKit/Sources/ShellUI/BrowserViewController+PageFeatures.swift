#if canImport(UIKit)
import BrowserCore
import DesignSystem
import FeatureUI
import LinkPresentation
import PerfSignposts
import SafariServices
import UIKit
import WebEngine
import WebKit

// FeatureUI can't import WebEngine (docs/architecture.md, "Downloads UI").
extension Download: DownloadListItem {}
extension DownloadCoordinator: DownloadListSource {}

// MARK: - Page features: zoom, PDF, downloads

extension BrowserViewController {
    /// Each step keeps the menu open and the sheet redraws it with the new percentage. The engine remembers the zoom
    /// per site.
    func zoomActions(for tab: Tab) -> [UIAction] {
        let zoomOut = UIAction(
            title: String(localized: "Zoom Out"), image: UIImage(systemName: "minus.magnifyingglass"),
            attributes: tab.canZoomOut ? [.keepsMenuPresented] : [.disabled, .keepsMenuPresented]
        ) { [weak tab] _ in
            tab?.zoomOut()
            Self.playZoomStep(tab)
        }
        zoomOut.accessibilityIdentifier = "menu.zoomOut"
        // Never dimmed: the percent always reads in ink.
        let shown = tab.zoomPercent.formatted(.percent)
        let percent = UIAction(
            title: shown, image: UIImage(systemName: "textformat.size"), attributes: [.keepsMenuPresented]
        ) { [weak tab] _ in
            guard let tab, tab.zoomPercent != 100 else { return }
            tab.resetZoom()
            Self.playZoomStep(tab)
        }
        percent.accessibilityIdentifier = "menu.zoomReset"
        percent.accessibilityLabel = tab.zoomPercent == 100
            ? String(localized: "Zoom, \(shown)", comment: "VoiceOver: the page's zoom, a percentage")
            : String(localized: "Zoom, \(shown), Actual Size", comment: "VoiceOver: the page's zoom, a percentage; a tap goes back to 100%")
        let zoomIn = UIAction(
            title: String(localized: "Zoom In"), image: UIImage(systemName: "plus.magnifyingglass"),
            attributes: tab.canZoomIn ? [.keepsMenuPresented] : [.disabled, .keepsMenuPresented]
        ) { [weak tab] _ in
            tab?.zoomIn()
            Self.playZoomStep(tab)
        }
        zoomIn.accessibilityIdentifier = "menu.zoomIn"
        return [zoomOut, percent, zoomIn]
    }

    private static func playZoomStep(_ tab: Tab?) {
        guard let tab else { return }
        (tab.zoomPercent == 100 ? Haptic.tap : Haptic.selection).play()
    }

    func pdfMenuItems(for tab: Tab) -> [UIMenuElement] {
        guard tab.isPDF else { return [] }
        let save = UIAction(title: String(localized: "Save PDF to Files"), image: UIImage(systemName: "arrow.down.doc")) { [weak tab] _ in
            tab?.saveToDownloads()
        }
        save.accessibilityIdentifier = "menu.savePDF"
        return [save]
    }

    // MARK: Translate Page

    /// Translate Page on a page in a language the user doesn't read; Show Original while it is translated.
    func translateMenuItems(for tab: Tab, item: TranslateItem) -> [UIMenuElement] {
        switch item {
        case .hidden:
            return []
        case .showOriginal:
            let subtitle = tab.translation == .translating ? String(localized: "Translating…") : nil
            let show = UIAction(title: String(localized: "Show Original"), subtitle: subtitle, image: UIImage(systemName: "translate")) { [weak tab] _ in
                tab?.showOriginal()
            }
            show.accessibilityIdentifier = "menu.translate"
            show.state = .on
            return [show]
        case .translate:
            // A page Screen Time covers offers nothing to translate (the engine refuses too).
            guard !session.pool.isBlockedByScreenTime(tab) else { return [] }
            let translate = UIAction(
                title: String(localized: "Translate Page"), subtitle: Self.languagePair(tab), image: UIImage(systemName: "translate")
            ) { [weak tab] _ in
                tab?.translate()
            }
            translate.accessibilityIdentifier = "menu.translate"
            return [translate]
        }
    }

    /// So the reader follows the page's translation. Called with every chrome update; the pool acts only on a change.
    func syncReaderTranslation() {
        guard let tab = currentTab else { return }
        session.pool.setReader(isShowingReader ? engineUI.reader.webView : nil, for: tab)
    }

    /// "French to English", in the user's language; nil when either name is unknown.
    static func languagePair(_ tab: Tab) -> String? {
        guard let source = tab.pageLanguage.flatMap(languageName), let target = tab.translationTarget.flatMap(languageName)
        else { return nil }
        return String(localized: "\(source) to \(target)")
    }

    static func languageName(_ language: Locale.Language) -> String? {
        guard let code = language.languageCode?.identifier else { return nil }
        // As the language writes it: "French" in English, "francés" in Spanish (no forced capital).
        return Locale.current.localizedString(forLanguageCode: code)
    }

    /// Once ever: the first page in a language the user doesn't read.
    func offerTranslationOnce() {
        let key = "PlainTranslateHintShown"
        // A test run's own suite, never the person's flag.
        let defaults = TestIsolation.defaults
        guard FixedChoices.translateHintShownOnce, !defaults.bool(forKey: key),
              let tab = currentTab, let language = tab.pageLanguage.flatMap(Self.languageName)
        else { return }
        let page = tab.url
        showToastWhenFree { [weak self, weak tab] in
            guard let self, let tab, tab === self.currentTab, tab.url == page, tab.translationTarget != nil,
                  tab.translation == .original, !defaults.bool(forKey: key), !self.session.pool.isBlockedByScreenTime(tab)
            else { return }
            defaults.set(true, forKey: key)
            self.tabsUI.toast.show(String(localized: "This page is in \(language)"), button: String(localized: "Translate")) { [weak tab] in
                tab?.translate()
            }
        }
    }

    // MARK: Print and Save as PDF

    /// Print and Save as PDF, on the reader's article while it shows. In the share sheet, so the page menu stays
    /// short enough for the Duo's outer screen.
    func exportActivities(_ rules: ControlRules) -> [UIActivity] {
        var activities: [UIActivity] = []
        if rules.print { activities.append(PageActivity.print) }
        if rules.saveAsPDF { activities.append(PageActivity.saveAsPDF) }
        return activities
    }

    /// Once the share sheet is gone: the print sheet and the PDF's share sheet present from the browser.
    func runExportActivity(_ type: UIActivity.ActivityType, after sheet: UIViewController) {
        let action: () -> Void
        switch type {
        case PageActivity.printType: action = { [weak self] in self?.printPage() }
        case PageActivity.saveAsPDFType: action = { [weak self] in self?.saveAsPDF() }
        default: return
        }
        if let coordinator = sheet.transitionCoordinator {
            coordinator.animate(alongsideTransition: nil) { _ in action() }
        } else {
            action()
        }
    }

    /// The reader's article while it shows, else the page.
    private func exportTarget() -> (tab: Tab, webView: WKWebView)? {
        guard let tab = currentTab else { return nil }
        guard let webView = engineUI.reader.webView ?? session.pool.webView(for: tab) else { return nil }
        return (tab, webView)
    }

    private func isStillExporting(_ tab: Tab, _ webView: WKWebView, document: URL?) -> Bool {
        guard currentTab === tab, presentedViewController == nil, webView.url == document, !webView.isLoading,
              let current = exportTarget()
        else { return false }
        return current.webView === webView
    }

    /// With the page's print formatter, so its `@media print` styles apply.
    func printPage() {
        guard let (tab, webView) = exportTarget() else { return Haptic.nothingThere.play() }
        let document = webView.url
        Task { [weak self] in
            let token = await PageExport.markDocument(in: webView)
            await PageExport.loadLazyImages(in: webView)
            guard await PageExport.isSameDocument(webView, token: token), let self,
                  self.isStillExporting(tab, webView, document: document)
            else { return }
            Signposts.signposter.emitEvent(Signposts.printPage)
            let info = UIPrintInfo(dictionary: nil)
            info.outputType = .general
            info.jobName = tab.title.isEmpty ? PageExport.fileName(title: nil, url: tab.url) : tab.title
            let controller = UIPrintInteractionController.shared
            controller.printInfo = info
            controller.printFormatter = webView.viewPrintFormatter()
            controller.present(animated: true)
        }
    }

    private static let pdfToast = "pdf"

    /// The file lives in a temporary folder until the share sheet closes.
    func saveAsPDF() {
        guard let (tab, webView) = exportTarget() else { return Haptic.nothingThere.play() }
        let interval = Signposts.signposter.beginInterval(Signposts.exportPDF)
        let document = webView.url
        Task { [weak self] in
            let token = await PageExport.markDocument(in: webView)
            await PageExport.loadLazyImages(in: webView)
            guard await PageExport.isSameDocument(webView, token: token), let self,
                  self.isStillExporting(tab, webView, document: document)
            else {
                return Signposts.signposter.endInterval(Signposts.exportPDF, interval, "cancelled")
            }
            let title = tab.title
            let data = await PageExport.pdf(of: webView, title: title) { [weak self] in
                self?.showToastWhenFree(id: Self.pdfToast) { [weak self] in
                    self?.tabsUI.toast.show(Toast(String(localized: "Saving as PDF…"), stay: .whileWorking, id: Self.pdfToast))
                }
            }
            let name = PageExport.fileName(title: title, url: tab.url)
            let file = await Task.detached(priority: .userInitiated) {
                try? PageExport.writeTemporaryFile(data, named: name)
            }.value
            Signposts.signposter.endInterval(Signposts.exportPDF, interval)
            let same = await PageExport.isSameDocument(webView, token: token)
            guard same, self.isStillExporting(tab, webView, document: document) else {
                self.removeToast(Self.pdfToast)
                if let file { Task.detached { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) } }
                return
            }
            guard let file, !data.isEmpty else {
                return self.showToastWhenFree(id: Self.pdfToast, isFailure: true) { [weak self] in
                    self?.tabsUI.toast.show(Toast(String(localized: "Couldn't save the PDF"), haptic: .failed, id: Self.pdfToast))
                }
            }
            self.removeToast(Self.pdfToast)
            let sheet = UIActivityViewController(activityItems: [file], applicationActivities: nil)
            sheet.completionWithItemsHandler = { [weak self] _, _, _, _ in
                self?.shareSheetDidClose()
                Task.detached { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
            }
            sheet.popoverPresentationController?.sourceItem = self.pill
            self.present(sheet, animated: true)
        }
    }

    /// Only while the list has a row.
    func downloadsMenuItems() -> [UIMenuElement] {
        let downloads = session.pool.downloads.downloads
        guard currentRules().downloads else { return [] }
        let running = downloads.count { $0.state == .inProgress }
        let subtitle = running == 0 ? nil : String(localized: "\(running) in progress")
        let item = UIAction(title: String(localized: "Downloads"), subtitle: subtitle, image: UIImage(systemName: "arrow.down.circle")) { [weak self] _ in
            self?.showDownloads()
        }
        item.accessibilityIdentifier = "menu.downloads"
        return [item]
    }

    func showDownloads() {
        let sheet = sheets.downloads(source: session.pool.downloads) { [weak self] in self?.closeSheet() }
        present(sheet, signpost: Signposts.downloadsShow)
    }

    // MARK: DownloadPresenter

    /// The start's tap waits a moment: a small file finishes first, and its success is then the one haptic.
    public func downloadDidStart(_ download: Download) {
        Task { [weak download] in
            try? await Task.sleep(for: FixedChoices.hapticDownloadStartDelay)
            if download?.state == .inProgress, download?.isWalletPass == false, download?.systemFile == nil { Haptic.tap.play() }
        }
    }

    /// Taken down by this as the private tabs lock.
    static let privateDownloadToast = "privateDownload"

    /// While the gallery or a sheet is up the toast waits: Show could not open Downloads there.
    public func downloadDidEnd(_ download: Download) {
        // Not after the unlock either, which may come while the file is moved: its row says it then.
        guard !download.isSavedByLock, !(download.isPrivate && session.pool.downloads.hidesPrivate) else { return }
        let name = download.filename
        let (sentence, isFailure): (String, Bool)
        switch download.state {
        case .finished where download.isUnreadablePass:
            (sentence, isFailure) = (String(localized: "Wallet couldn't read \(name)"), true)
        case .finished: (sentence, isFailure) = (String(localized: "\(name) downloaded"), false)
        case .failed: (sentence, isFailure) = (String(localized: "\(name) didn't download"), true)
        case .inProgress, .cancelled, .inWallet, .handedOff: return
        }
        // The outcome's haptic plays with its toast, not when the file lands.
        showToastWhenFree(id: download.id.uuidString, isFailure: isFailure) { [weak self] in
            guard let self else { return }
            // Its private session has ended, or the private tabs are locked: nothing of it is named.
            guard !download.isPrivate || session.pool.downloads.downloads.contains(where: { $0 === download }) else { return }
            tabsUI.toast.show(Toast(
                sentence, name: name, button: Toast.Button(String(localized: "Show")), haptic: isFailure ? .failed : .success,
                id: download.isPrivate ? Self.privateDownloadToast : nil
            ) { [weak self] in self?.showDownloads() })
        }
    }
}

/// With the title for the sheet's header and a mail's subject: a bare URL shows only the host there.
nonisolated final class PageShareItem: NSObject, UIActivityItemSource {
    let url: URL
    let title: String?

    init(url: URL, title: String?) {
        self.url = url
        self.title = title
        super.init()
    }

    func activityViewControllerPlaceholderItem(_ controller: UIActivityViewController) -> Any { url }

    func activityViewController(_ controller: UIActivityViewController, itemForActivityType type: UIActivity.ActivityType?) -> Any? {
        url
    }

    func activityViewController(_ controller: UIActivityViewController, subjectForActivityType type: UIActivity.ActivityType?) -> String {
        title ?? ""
    }

    func activityViewControllerLinkMetadata(_ controller: UIActivityViewController) -> LPLinkMetadata? {
        let metadata = LPLinkMetadata()
        metadata.originalURL = url
        metadata.url = url
        metadata.title = title
        return metadata
    }
}

/// The system's own Add to Home Screen (docs/decisions.md, "Add to Home Screen"). The tab's web view is never
/// handed to the sheet: the pool owns every web view.
nonisolated final class HomeScreenItem: NSObject, SFAddToHomeScreenActivityItem {
    let url: URL
    let title: String
    let iconItemProvider: NSItemProvider?

    private init(url: URL, title: String, icon: NSItemProvider?) {
        self.url = url
        self.title = title
        self.iconItemProvider = icon
        super.init()
    }

    /// Nil where the sheet offers no Add to Home Screen: a private tab (an icon is a lasting trace of the page), or an
    /// address that is not a web page (the system takes http and https only). `icon` nil: the system draws its own.
    static func make(
        url: URL, title: String?, isPrivate: Bool, icon: (@MainActor @Sendable () async -> UIImage?)?
    ) -> HomeScreenItem? {
        guard !isPrivate, let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host(), !host.isEmpty else { return nil }
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = trimmed.isEmpty ? (host.hasPrefix("www.") ? String(host.dropFirst(4)) : host) : trimmed
        return HomeScreenItem(url: url, title: name, icon: icon.map(Self.iconProvider))
    }

    /// Loaded only if the sheet asks for it.
    private static func iconProvider(_ load: @escaping @MainActor @Sendable () async -> UIImage?) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.registerObject(ofClass: UIImage.self, visibility: .all) { completion in
            Task { @MainActor in
                let image = await load()
                completion(image, image == nil ? CocoaError(.fileReadNoSuchFile) : nil)
            }
            return nil
        }
        return provider
    }
}

/// One of Plain's actions in the share sheet. The browser runs it after the sheet is gone.
nonisolated final class PageActivity: UIActivity {
    static let printType = UIActivity.ActivityType("dev.abrahamgonzalez.plainbrowser.print")
    static let saveAsPDFType = UIActivity.ActivityType("dev.abrahamgonzalez.plainbrowser.saveAsPDF")

    static var print: PageActivity { PageActivity(type: printType, title: String(localized: "Print"), symbol: "printer") }
    static var saveAsPDF: PageActivity {
        PageActivity(type: saveAsPDFType, title: String(localized: "Save as PDF"), symbol: "doc.richtext")
    }

    private let type: UIActivity.ActivityType
    private let title: String
    private let symbol: String

    private init(type: UIActivity.ActivityType, title: String, symbol: String) {
        self.type = type
        self.title = title
        self.symbol = symbol
        super.init()
    }

    override class var activityCategory: UIActivity.Category { .action }
    override var activityType: UIActivity.ActivityType? { type }
    override var activityTitle: String? { title }
    override var activityImage: UIImage? { UIImage(systemName: symbol) }
    override func canPerform(withActivityItems activityItems: [Any]) -> Bool { true }
    override func perform() { activityDidFinish(true) }
}
#endif
