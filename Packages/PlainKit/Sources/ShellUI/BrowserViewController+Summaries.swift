#if canImport(UIKit)
import BrowserCore
import DesignSystem
import FeatureUI
import Intelligence
import Messages
import PerfSignposts
import Reader
import SwiftUI
import TipKit
import UIKit
import WebEngine

/// The summary on screen (or kept behind a source opened from it). One at a time: a new summary
/// replaces it.
final class SummaryUIState {
    var run: SummaryRun?
    var screen: SummaryScreenModel?
    var input: SummaryRun.Input?
    /// Sources open in private tabs when the summary started from one.
    var isPrivate = false
    /// The sheet is closing to show a source: the run keeps going, and Back on that tab's first
    /// page brings the summary back.
    var keepsRun = false
    weak var returnTab: WebEngine.Tab?
    /// Sends summary reports (`POST /v1/ai-reports`), made on the first Send.
    var reports: AIReportClient?
    #if DEBUG
    /// `-PlainAIReportFails` failed its one Send.
    var failedTestReport = false
    #endif
    /// The page Browse for Me started over from the fresh search after time away: Search Instead
    /// opens a new tab over it, as a search from that field would (the one exception to typing in
    /// place). Nil from the pill or a new tab: Search Instead loads in the tab on screen.
    weak var freshSearchPage: WebEngine.Tab?
}

// MARK: - Browse for Me and Summarize Page

extension BrowserViewController {
    /// Whether `text` would search rather than open an address.
    static func isSearch(_ text: String) -> Bool {
        if case .search = AddressBarInput(text) { return true }
        return false
    }

    /// Browse for Me, the first item in the suggestion list, by the rules: shown (with its place)
    /// while the text would search and the model can run, gone with no leftover space otherwise.
    /// Cheap (no pass over the tabs): it runs per keystroke.
    @discardableResult
    func updateBrowseForMe(query: String) -> Bool {
        var state = ChromeState()
        state.isEditing = true
        state.isAIAvailable = session.summaries.isAvailable
        state.queryIsSearch = Self.isSearch(query)
        let rules = ControlRules(state)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return sheet.setBrowseForMe(query: rules.browseForMe && !trimmed.isEmpty ? trimmed : nil)
    }

    /// The model's answer changed (Apple Intelligence turned on, the model ready): the entries
    /// follow at once, the search sheet's row included.
    func summaryAvailabilityChanged() {
        // A summary on its way when the model goes away ends in one line, not a stuck spinner; a
        // finished one stays to be read.
        if !session.summaries.isAvailable, let run = summaryUI.run, run.isRunning {
            Signposts.signposter.emitEvent(Signposts.systemAccessNotice, "summary ended: model unavailable")
            run.end(with: .unavailable)
        }
        updateButtons()
        guard isEditingAddress else { return }
        updateFieldAccessory()
        // As `queryChanged` sees it: the page's own address, untouched, is not a query.
        let text = pill.textField.text ?? ""
        if updateBrowseForMe(query: text == pageAddress?.absoluteString ? "" : text) {
            sheet.applyHeaderNow()
        }
    }

    /// Summarize Page, in the page menu's row with Find and Reader.
    func summarizeMenuItems(_ rules: ControlRules) -> [UIMenuElement] {
        guard rules.summarizePage else { return [] }
        let action = UIAction(title: String(localized: "Summarize Page"), image: UIImage(systemName: "text.line.3.summary")) { [weak self] _ in
            self?.summarizePage()
        }
        action.accessibilityIdentifier = "menu.summarize"
        return [action]
    }

    // MARK: Starting

    func browseForMe(_ query: String) {
        // Dictation ends first: `query` is what the person saw, and nothing heard later changes it.
        focusUI.dictation.stop()
        Haptic.tap.play()
        let isPrivate = currentTab?.isPrivate ?? false
        // Read before the field closes: closing it ends the fresh search.
        let freshSearchPage = launchUI.isFreshSearch ? currentTab.flatMap { session.tabs.isEmpty($0.id) ? nil : $0 } : nil
        endAddressEditing()
        let input = SummaryRun.Input.search(query, engine: data.searchEngine)
        guard let screen = presentSummary(
            SummaryProgress(subject: .search(query), stage: .searching(engine: data.searchEngine.name)), isPrivate: isPrivate
        ) else { return }
        summaryUI.freshSearchPage = freshSearchPage
        summaryUI.input = input
        startRun(input, on: screen)
    }

    /// Where Summarize Page came from: the menu (the pinch tip may show in its sheet) or the
    /// pinch (which retires that tip).
    enum SummarizeSource { case menu, pinch }

    func summarizePage(from source: SummarizeSource = .menu) {
        guard let tab = currentTab, let page = session.pool.webView(for: tab), let url = pageAddress else { return }
        // A page Screen Time covers has no text to give.
        guard pageContentIsReadable(tab) else { return Haptic.nothingThere.play() }
        let title = tab.title.isEmpty ? BrowseForMe.siteName(url) : tab.title
        guard let screen = presentSummary(
            SummaryProgress(subject: .page(title: title, url: url), stage: .writing), isPrivate: tab.isPrivate,
            tip: source == .menu && presentedViewController == nil ? PinchToSummarizeTip.forMenuSummary() : nil
        ) else { return }
        if source == .pinch { PinchToSummarizeTip.pinchUsed() }
        // Weak: a page closed meanwhile has no text to give.
        // Whether the page was loading when the last read began: a load that ends during the read
        // still earns the second read.
        let loadingAtRead = SummaryLoadFlag()
        let input = SummaryRun.Input.page(title: title, url: url, read: { [weak self, weak page, weak tab] in
            // Read again on each run (Try Again too): a limit that came meanwhile covers it.
            guard let page, let tab, self?.pageContentIsReadable(tab) == true else { return nil }
            loadingAtRead.value = tab.isLoading
            return try await ReaderExtractor.text(in: page, limit: FixedChoices.summaryMaxPageText)
        }, settle: { [weak self, weak tab] in
            // A page summarized while it loads may not have its text yet: wait for the load, then
            // read again, only if it is still the same page and still readable.
            guard let tab, loadingAtRead.value || tab.isLoading else { return false }
            let clock = ContinuousClock()
            let deadline = clock.now + FixedChoices.summaryLoadWait
            while tab.isLoading, clock.now < deadline {
                do { try await Task.sleep(for: FixedChoices.hiddenPageReadyPoll) } catch { return false }
            }
            return tab.url == url && self?.pageContentIsReadable(tab) == true
        })
        summaryUI.input = input
        startRun(input, on: screen)
    }

    /// Shows the summary sheet with its first state and wires its actions, or nil when another
    /// sheet is up (nothing then starts out of sight). Replaces a summary kept from before.
    private func presentSummary(_ progress: SummaryProgress, isPrivate: Bool, tip: (any Tip)? = nil) -> SummaryScreenModel? {
        guard presentedViewController == nil else { return nil }
        cancelSummary()
        let screen = SummaryScreenModel(progress: progress)
        screen.tip = tip
        screen.onDone = { [weak self] in self?.closeSheet() }
        screen.onOpenSource = { [weak self] url, background in self?.openSummarySource(url, background: background) }
        screen.onRetry = { [weak self, weak screen] in
            guard let self, let screen, let input = summaryUI.input else { return }
            summaryUI.run?.cancel()
            startRun(input, on: screen)
        }
        // Search Instead is the query the user typed, searched: it loads where a typed search
        // does, in the tab on screen (owner, 2026-11-30: "Same tab"), or in a new tab over the
        // page from the fresh search after time away, as that field's search does.
        screen.onSearchInstead = { [weak self] query in
            guard let self, let url = data.searchEngine.resultsURL(for: query) else { return }
            let page = summaryUI.freshSearchPage
            // The tap's ticket, taken now: the sheet's close is a wait (a later ask owns the pane).
            let cause = PaneCause.late(sidePaneUI.ticket(), door: "summary.searchInstead")
            closeSheet { [weak self] in
                guard let self else { return }
                guard let page, page === currentTab else {
                    load(url, kind: .typed)
                    givePageItsRoom(for: .requestedTab, cause: cause)
                    return
                }
                let tab = session.tabs.newTab(isPrivate: page.isPrivate, opener: page)
                engineUI.typedVisitTabs.insert(tab.id)
                tab.load(url)
                showPicked(tab, cause: cause)
            }
        }
        screen.onSendReport = { [weak self] report, id, reason in
            guard let self else { return false }
            return await sendSummaryReport(report, id: id, reason: reason)
        }
        summaryUI.freshSearchPage = nil
        summaryUI.screen = screen
        summaryUI.isPrivate = isPrivate
        showSummarySheet(screen, signpost: Signposts.summaryShow)
        return screen
    }

    /// One report, sent anonymously (`AIReportClient`): signed in or not, private tab or not.
    private func sendSummaryReport(_ report: AIReport, id: UUID, reason: AIReportReason) async -> Bool {
        #if DEBUG
        // UI tests and screenshots: no network. `-PlainAIReportFails`: the first Send fails, so
        // the sheet's error line and the second try can be seen.
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-PlainTestSummaries") {
            try? await Task.sleep(for: .milliseconds(300))
            if arguments.contains("-PlainAIReportFails"), !summaryUI.failedTestReport {
                summaryUI.failedTestReport = true
                return false
            }
            return true
        }
        #endif
        let client = summaryUI.reports ?? AIReportClient.live()
        summaryUI.reports = client
        return await client.send(report, id: id, reason: reason)
    }

    /// The summary sheet is up (not closing to show a source, not behind another sheet).
    private var isShowingSummarySheet: Bool {
        !summaryUI.keepsRun && presentedViewController?.view.accessibilityIdentifier == "summarySheet"
            && presentedViewController?.presentedViewController == nil
    }

    private func showSummarySheet(_ screen: SummaryScreenModel, signpost: StaticString) {
        let host = UIHostingController(rootView: SummaryView(model: screen))
        // A page sheet in compact width, a centered card in a regular window (FeatureSheets.sheet).
        host.modalPresentationStyle = .formSheet
        host.view.accessibilityIdentifier = "summarySheet"
        present(host, signpost: signpost) { [weak self] in self?.summarySheetClosed() }
    }

    private func startRun(_ input: SummaryRun.Input, on screen: SummaryScreenModel) {
        let browsing: (any ResultsReading & PageReading)?
        if case .search = input { browsing = session.summaries.makeBrowsing() } else { browsing = nil }
        let run = SummaryRun(input, model: session.summaries.model, results: browsing, pages: browsing, modelIsFree: focusUI.dictation.released) { [weak self, weak screen] progress in
            guard let screen else { return }
            let before = screen.progress.stage
            screen.apply(progress)
            // The model went away under the run: read its state again, so the entries leave now
            // (and come back by themselves once it is ready), not on the next return to the app.
            if progress.stage == .failed(.unavailable), before != progress.stage { self?.session.summaries.refresh() }
            // Done or failed, once, while the sheet shows it: the user waited (haptics plan, §4.8).
            // Behind a source, the sheet says so when it comes back.
            guard let self, let haptic = progress.stage.outcomeHaptic(after: before), self.isShowingSummarySheet else { return }
            haptic.play(in: self.view)
        }
        summaryUI.run = run
        run.start()
    }

    // MARK: Closing and sources

    /// Done or a swipe down: everything stops and goes, unless the sheet closed to show a source.
    private func summarySheetClosed() {
        if summaryUI.keepsRun {
            summaryUI.keepsRun = false
            return
        }
        cancelSummary()
    }

    func cancelSummary() {
        summaryUI.run?.cancel()
        summaryUI.run = nil
        summaryUI.screen = nil
        summaryUI.input = nil
        summaryUI.returnTab = nil
    }

    /// A citation or a source row: a new tab, shown (the summary waits behind it, Back returns),
    /// or one behind the page from the row's menu.
    private func openSummarySource(_ url: URL, background: Bool) {
        let isPrivate = summaryUI.isPrivate
        if background {
            Signposts.signposter.emitEvent(Signposts.summaryOpenSource, "background")
            let tab = session.tabs.newTab(isPrivate: isPrivate, inBackground: true)
            tab.load(url)
            Haptic.success.play()
            return
        }
        Signposts.signposter.emitEvent(Signposts.summaryOpenSource, "new tab")
        summaryUI.keepsRun = true
        let cause = PaneCause.late(sidePaneUI.ticket(), door: "summary.source")
        closeSheet { [weak self] in
            guard let self else { return }
            let tab = session.tabs.newTab(isPrivate: isPrivate)
            tab.load(url)
            showPicked(tab, cause: cause)
            summaryUI.returnTab = tab
        }
    }

    /// Back from a source's first page: the summary as it was, or as far as it has been written.
    func reopenSummary() {
        guard let screen = summaryUI.screen, presentedViewController == nil else { return }
        summaryUI.returnTab = nil
        showSummarySheet(screen, signpost: Signposts.summaryShowAgain)
    }
}

/// A summary's note of whether its page was loading when its text was read (`summarizePage`).
@MainActor private final class SummaryLoadFlag: Sendable {
    var value = false
}
#endif
