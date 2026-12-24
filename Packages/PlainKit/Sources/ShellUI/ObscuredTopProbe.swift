#if DEBUG && canImport(UIKit)
import UIKit

/// Debug only (`-PlainObscuredProbe`, StickyHeaderTests): a hidden label "obscured.probe" holds
/// the page's obscured top as Plain last set it and the web view's own, every 0.2 s, so the test
/// tells Plain's fault from WebKit's fixed layer lagging behind (docs/feedback.md, WebKit).
extension BrowserViewController {
    func installObscuredTopProbe() {
        guard ProcessInfo.processInfo.arguments.contains("-PlainObscuredProbe"),
              view.viewWithTag(0x0B5C) == nil else { return }
        let label = UILabel(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        label.tag = 0x0B5C
        label.alpha = 0.01
        label.accessibilityIdentifier = "obscured.probe"
        view.addSubview(label)
        Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self, weak label] _ in
            MainActor.assumeIsolated {
                guard let self, let label else { return }
                let wk = self.currentTab.map { self.session.pool.obscuredTop(for: $0) } ?? -1
                label.text = String(format: "app %.3f wk %.3f", self.duo.top.pageObscuredTop ?? -1, wk)
                label.accessibilityLabel = label.text
            }
        }
    }
}
#endif
