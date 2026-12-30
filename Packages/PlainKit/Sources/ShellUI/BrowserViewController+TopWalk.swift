#if canImport(UIKit) && DEBUG
import BrowserCore
import UIKit

// MARK: - The top bar walk (Debug builds)

extension BrowserViewController {
    /// Debug builds only (`-PlainTopWalk <steps>`, `-PlainTopWalkStep <seconds>`, default 2.5): walks
    /// the top bar through its states on the page on screen, one step per interval, for a recording of
    /// the Duo's inner screen (XCUITest waits 60 s for the app to go idle before each step there).
    /// Steps, comma-separated: `mid` (the page 900 pt down), `deeper` (700 pt more), `collapse`,
    /// `slowcollapse` (1.5 s), `at:<progress>` (the bar held there), `expand`, `tap` (on the collapsed
    /// band), `top` (as a status bar tap), `find`, `reader`, `readerclose`, `back`, `forward`, `split`,
    /// `switcher`, `show:<index>` (the shown mode's tab), `bg:<url>` (a tab opened behind),
    /// `load:<url>`, `private:<url>`, `scroll` (4,000 pt in 2 s), `sidebar`, `titles`,
    /// `layout:<above|left|right>`, `focus`, `unfocus`, `wait`.
    /// Each step is logged (`duo` category: `top walk: <n> <step>`), to match a recording's frames.
    public func debugTopWalk(_ steps: String?, step: Double?) {
        guard let steps, !steps.isEmpty else { return }
        let list = steps.split(separator: ",").map(String.init)
        let interval = step ?? 2.5
        // `-PlainNoTopBand`: the band's glass off, for an A/B of its cost (`scroll`).
        if ProcessInfo.processInfo.arguments.contains("-PlainNoTopBand") { duo.top.band.glass.isHidden = true }
        Task { [weak self] in
            // After `debugSetUp` opened the pages (1.5 s) and they loaded.
            try? await Task.sleep(for: .seconds(8))
            for (index, name) in list.enumerated() {
                guard let self else { return }
                DuoUIState.logger.notice("top walk: \(index, privacy: .public) \(name, privacy: .public)")
                self.runTopWalkStep(name)
                try? await Task.sleep(for: .seconds(interval))
            }
            DuoUIState.logger.notice("top walk: done")
        }
    }

    private func runTopWalkStep(_ name: String) {
        let scrollView = isShowingReader ? engineUI.reader.webView?.scrollView : pageScrollView
        let top = -(scrollView?.adjustedContentInset.top ?? 0)
        switch name {
        case "mid":
            scrollView?.setContentOffset(CGPoint(x: 0, y: top + 900), animated: false)
        case "deeper":
            if let scrollView {
                scrollView.setContentOffset(CGPoint(x: 0, y: scrollView.contentOffset.y + 700), animated: false)
            }
        case "collapse":
            debugSettleCollapse(at: ChromeRest.pill.progress)
        case "slowcollapse":
            let target = ChromeRest.pill.progress
            TopWalkTicker.run(duration: 1.5) { [weak self] t in
                self?.debugPlaceCollapse(at: target * t)
                if t >= 1 { self?.debugSettleCollapse(at: target) }
            }
        case "expand":
            revealChrome(.scrollUp)
        case "tap":
            duo.top.band.onTap()
        case "top":
            scrollView?.setContentOffset(CGPoint(x: 0, y: top), animated: false)
            revealChrome(.pageTop)
        case "find":
            findOnPage(cause: .user)
        case "reader":
            openReader()
        case "readerclose":
            closeReader(animated: true)
        case "back":
            performBack()
        case "forward":
            currentTab?.goForward()
        case "scroll":
            if let scrollView { TopWalkScroller.run(scrollView, by: 4000, duration: 2) }
        case "split":
            if let current = currentTab { openInOtherPane(current, cause: .user) }
        case "switcher":
            _ = presentGallery(source: "walk")
        case let open where open.hasPrefix("bg:"):
            if let url = URL(string: String(open.dropFirst(3))) { session.tabs.newTab(url: url, inBackground: true).load(url) }
        case let pick where pick.hasPrefix("show:"):
            let list = session.tabs.entries(private: showsPrivateMode)
            if let index = Int(pick.dropFirst(5)), list.indices.contains(index) { show(session.tabs.tab(list[index].id)) }
        case "focus":
            beginAddressEditing()
        case "unfocus":
            endAddressEditing()
        case "sidebar":
            _ = toggleSidebar()
        case "titles":
            if let layout = duo.layout, layout.showsSidebar {
                setSidebar(layout.sidebar == .expanded ? .rail : .expanded, flicked: false)
            }
        case let choice where choice.hasPrefix("layout:"):
            if let layout = TabLayout(rawValue: String(choice.dropFirst(7))), layout != duo.tabLayout {
                duo.tabLayout = layout
                view.setNeedsLayout()
            }
        case let place where place.hasPrefix("at:"):
            // 0 expanded, 1 the pill, 2 hidden.
            if let value = Double(place.dropFirst(3)) { debugPlaceCollapse(at: CGFloat(value)) }
        case let load where load.hasPrefix("load:"):
            if let url = URL(string: String(load.dropFirst(5))) { currentTab?.load(url) }
        case let open where open.hasPrefix("private:"):
            if let url = URL(string: String(open.dropFirst(8))) {
                let tab = session.tabs.newTab(isPrivate: true)
                show(tab)
                tab.load(url)
            }
        default:
            break
        }
    }
}

@MainActor
private final class TopWalkScroller: NSObject {
    private static var running: TopWalkScroller?
    private let scrollView: UIScrollView
    private let start: CGFloat
    private let distance: CGFloat
    private let duration: CFTimeInterval
    private var began: CFTimeInterval = 0
    private var link: CADisplayLink?

    private init(_ scrollView: UIScrollView, distance: CGFloat, duration: CFTimeInterval) {
        self.scrollView = scrollView
        self.start = scrollView.contentOffset.y
        self.distance = distance
        self.duration = duration
    }

    static func run(_ scrollView: UIScrollView, by distance: CGFloat, duration: CFTimeInterval) {
        let scroller = TopWalkScroller(scrollView, distance: distance, duration: duration)
        running = scroller
        let link = CADisplayLink(target: scroller, selector: #selector(step(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        scroller.link = link
        link.add(to: .main, forMode: .common)
    }

    @objc private func step(_ link: CADisplayLink) {
        if began == 0 { began = link.timestamp }
        let t = min((link.timestamp - began) / duration, 1)
        let maxY = scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom
        scrollView.contentOffset.y = min(start + distance * CGFloat(t), maxY)
        guard t >= 1 else { return }
        link.invalidate()
        Self.running = nil
    }
}
/// Calls `tick` with the share of `duration` gone, once per display frame, until 1.
@MainActor
private final class TopWalkTicker: NSObject {
    private static var running: TopWalkTicker?
    private let duration: CFTimeInterval
    private let tick: (CGFloat) -> Void
    private var began: CFTimeInterval = 0
    private var link: CADisplayLink?

    private init(duration: CFTimeInterval, tick: @escaping (CGFloat) -> Void) {
        self.duration = duration
        self.tick = tick
    }

    static func run(duration: CFTimeInterval, tick: @escaping (CGFloat) -> Void) {
        let ticker = TopWalkTicker(duration: duration, tick: tick)
        running = ticker
        let link = CADisplayLink(target: ticker, selector: #selector(step(_:)))
        ticker.link = link
        link.add(to: .main, forMode: .common)
    }

    @objc private func step(_ link: CADisplayLink) {
        if began == 0 { began = link.timestamp }
        let t = min((link.timestamp - began) / duration, 1)
        tick(CGFloat(t))
        guard t >= 1 else { return }
        link.invalidate()
        Self.running = nil
    }
}
#endif
