#if canImport(UIKit)
import DesignSystem
import UIKit
import WebKit

/// What a tab's web view shows until its first page has painted: the tab's own ground, private's
/// black paper or Plain's paper, in the place of the white WebKit draws for its empty document
/// (docs/decisions.md, "A tab shows its own ground until its page paints").
///
/// A plain view over the web view, once in its life: the page under it is never changed, and
/// WebKit's own drawing says when it goes. WebKit keeps the empty document on screen until the
/// first page has something to draw, then puts that page's root view in the empty one's place
/// and sets the scroll view's content size, in one transaction: the ground leaves in the same one,
/// so no frame shows white between the two and none shows the ground over a painted page.
@MainActor
final class PageGround {
    private let cover = UIView()
    private weak var webView: WKWebView?
    /// WebKit's content view: the scroll view's first subview while nothing else is in it.
    private weak var content: UIView?
    private var watch: NSKeyValueObservation?
    /// The root view of the empty document, once the tab's page has committed.
    private var emptyRoot: UIView?
    private var hasCommitted = false
    /// A PDF is drawn in a view of its own: what WebKit draws of a document before it is white.
    private var isPDF = false
    /// The page said that it painted: WebKit's next drawing shows it.
    private var hasPainted = false
    /// The wait after the load's end, until another load begins.
    private var endWait: Task<Void, Never>?
    /// Asks the empty document of a window a script opened whether its opener has written into it.
    private var writeWatch: Task<Void, Never>?
    /// The wait for what one document said of its paint: another document's commit ends it.
    private var paintWait: Task<Void, Never>?
    private let paints: @MainActor () async -> Bool
    private let givesEdgesBack: @MainActor () -> Void
    private let lifted: @MainActor () -> Void

    /// - Parameters:
    ///   - paints: true once the committed page has painted, false when it can't say. Asked only when
    ///     the empty document was never drawn, so nothing tells its root view from the page's.
    ///   - givesEdgesBack: the area past the page's edges is the page's own again.
    ///   - lifted: the ground is gone.
    init(
        over webView: WKWebView, isPrivate: Bool, paints: @escaping @MainActor () async -> Bool,
        givesEdgesBack: @escaping @MainActor () -> Void, lifted: @escaping @MainActor () -> Void
    ) {
        self.webView = webView
        self.paints = paints
        self.givesEdgesBack = givesEdgesBack
        self.lifted = lifted
        content = webView.scrollView.subviews.first
        cover.frame = webView.bounds
        cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        // It takes the touches too: nothing under it can be seen, so nothing under it is tapped.
        cover.accessibilityElementsHidden = true
        // A private tab is black in a light Plain too.
        if isPrivate { cover.overrideUserInterfaceStyle = .dark }
        Paper.apply(to: cover, private: isPrivate)
        webView.addSubview(cover)
        // What the shell draws beside the page (a split's gutter, the side bar's veil) reads this.
        webView.underPageBackgroundColor = isPrivate ? Palette.coal : Palette.background.resolvedColor(with: webView.traitCollection)
    }

    deinit {
        // The tab closed under it.
        writeWatch?.cancel()
        paintWait?.cancel()
        endWait?.cancel()
    }

    /// A window a script opened: its opener can write into the empty document itself, and then no
    /// page comes to take the ground away. `written` returns true once something is in it, false when
    /// the document could not be asked.
    func watchForWriting(_ written: @escaping @MainActor () async -> Bool) {
        writeWatch = Task { [weak self] in
            for _ in 1...EngineChoices.pageGroundWriteAsks {
                let isWritten = await written()
                guard !Task.isCancelled, self != nil else { return }
                if isWritten { break }
                try? await Task.sleep(for: EngineChoices.pageGroundWriteAskWait)
                guard !Task.isCancelled else { return }
            }
            // Written, or never answered: what is there must show.
            guard let self else { return }
            hasPainted = true
            givesEdgesBack()
            paintWait = lift(after: EngineChoices.pageGroundPaintWait)
        }
    }

    /// The tab's page is in, not drawn yet. `isBlank`: an `about:` page, which in a window a script
    /// opened is only the empty document its opener may still write into.
    func pageCommitted(isBlank: Bool, isPDF: Bool) {
        if isBlank, writeWatch != nil { return }
        self.isPDF = isPDF
        writeWatch?.cancel()
        writeWatch = nil
        // What the document before it said of its paint is not this one's.
        if let paintWait {
            paintWait.cancel()
            self.paintWait = nil
            hasPainted = false
            emptyRoot = documentRoot
        }
        guard !hasCommitted, let webView else { return }
        hasCommitted = true
        // Now, under the cover, not with it: WebKit applies this color a turn later, and the page's
        // first frame had the ground's strips above and below it.
        givesEdgesBack()
        emptyRoot = documentRoot
        // WebKit sets the content size at every drawing it applies, changed or not.
        watch = webView.scrollView.observe(\.contentSize) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.didDraw() }
        }
    }

    /// The load is over. A page always draws within moments of it; a PDF's own view is up.
    func loadEnded() {
        guard hasCommitted else { return }
        endWait?.cancel()
        endWait = lift(after: isPDF ? EngineChoices.pageGroundPaintWait : EngineChoices.pageGroundLoadEndWait)
    }

    /// Another load began before anything was drawn: the last one's end says nothing about it.
    func loadBegan() {
        endWait?.cancel()
        endWait = nil
    }

    private func didDraw() {
        guard !isPDF, let root = documentRoot else { return }
        if hasPainted { return lift() }
        guard let emptyRoot else {
            // The first drawing of all came after the commit: it can still be the empty document's.
            self.emptyRoot = root
            paintWait = Task { [weak self, paints] in
                let limit = ContinuousClock.now + .milliseconds(EngineChoices.pageGroundPaintLimitMs)
                // An early "no" is no answer (the page's address is still changing): ask again.
                while await !paints(), !Task.isCancelled, ContinuousClock.now < limit {
                    try? await Task.sleep(for: EngineChoices.pageGroundWriteAskWait)
                }
                guard !Task.isCancelled, let self else { return }
                hasPainted = true
                paintWait = lift(after: EngineChoices.pageGroundPaintWait)
            }
            return
        }
        if root !== emptyRoot { lift() }
    }

    @discardableResult
    private func lift(after wait: Duration) -> Task<Void, Never> {
        Task { [weak self] in
            try? await Task.sleep(for: wait)
            if !Task.isCancelled { self?.lift() }
        }
    }

    private func lift() {
        guard cover.superview != nil else { return }
        watch?.invalidate()
        watch = nil
        endWait?.cancel()
        writeWatch?.cancel()
        paintWait?.cancel()
        emptyRoot = nil
        cover.removeFromSuperview()
        lifted()
    }

    /// The root view of the document WebKit has drawn, under the content view's two containers and
    /// the page's own; nil before any. WebKit makes another for each document. Were it ever built
    /// another way, the end of the load takes the ground away.
    private var documentRoot: UIView? {
        content?.subviews.first?.subviews.first?.subviews.first?.subviews.first
    }
}
#endif
