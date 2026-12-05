import BrowserCore
import Foundation

/// Whether any page has media going, across every tab of every pool and window, as one value
/// (docs/research/lobby-music.md §1.1 rule 3): a tab that plays media (heard or muted), is in
/// picture in picture or fullscreen, or uses the camera or the microphone. Plain's own music
/// (the lobby's) never plays while it is true.
///
/// Tabs report themselves as those states change (`Tab.set`) and when they go away. A tab that
/// was discarded or never loaded has no media. The hidden pages' pool plays none (media is off
/// there), so it never reports.
public final class PageMediaPresence {
    public static let shared = PageMediaPresence()

    /// Any tab has media.
    public var hasMedia: Bool { !tabs.isEmpty }
    /// Grows with every change of `hasMedia`: a reader that kept a value can tell it is stale.
    public private(set) var generation = 0
    /// Runs on every change of `hasMedia`.
    public var onChange: (() -> Void)?

    private var tabs: Set<TabID> = []

    init() {}

    func update(_ tab: TabID, hasMedia: Bool) {
        let before = self.hasMedia
        if hasMedia { tabs.insert(tab) } else { tabs.remove(tab) }
        guard self.hasMedia != before else { return }
        generation += 1
        onChange?()
    }
}

#if canImport(UIKit)
extension Tab {
    /// What `PageMediaPresence` counts: paused media is not known to the engine and is not
    /// counted (nothing of the page's can be heard or is being recorded).
    var hasPageMedia: Bool {
        isPlayingMedia || isPlayingAudibly || isInPictureInPicture || isFullscreen || isCapturingMedia
    }
}
#endif
