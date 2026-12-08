#if canImport(UIKit)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit

/// What one title row shows when the page's title doesn't fit it (docs/decisions.md, "Short tab
/// titles"): the full title when it fits; else the longest short form that fits ("AirPods Pro –
/// Amazon", then "AirPods Pro"); else the shortest, cut by the label. Short forms come from
/// `ShortTitles`; a row asks for the model's only when even the rules' result is cut.
///
/// Only the label's text changes: VoiceOver, menus, sharing and the drag's name keep the full
/// title. A short form that arrives later crossfades in (`Motion.crossfade`), never a jump; the
/// list holds it while a finger is down (`ShortTitleRefresh`).
@MainActor
final class ShortTitleBinding {
    private weak var label: UILabel?
    private var shortTitles: ShortTitles?
    private var full = ""
    private var title = ""
    private var url: URL?
    private var isPrivate = false
    /// The inputs of the last fit, to skip measuring again for the same row.
    private var fitted: (text: String, width: CGFloat, font: UIFont, short: ShortTitle?)?
    /// The title's room when the row sizes the label to its text (the tab strip centers the
    /// tile and title as one group, so the label is only as wide as what it shows): the widest
    /// the label may grow, given by the row's layout. Nil: the label's own width.
    private var room: CGFloat?

    init(label: UILabel) {
        self.label = label
    }

    /// The key the row shows now, for a refresh; nil while it has no title to shorten.
    private(set) var key: ShortTitleKey?

    /// The row's page. `full` is what the row shows when it fits (`displayTitle`, or the sidebar's
    /// `compactTitle`); `title` is the page's own title (empty: nothing to shorten).
    func show(full: String, title: String, url: URL?, isPrivate: Bool, shortTitles: ShortTitles?) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        self.full = full
        self.title = trimmed
        self.url = url
        self.isPrivate = isPrivate
        self.shortTitles = shortTitles
        key = trimmed.isEmpty || shortTitles == nil ? nil : ShortTitleKey(url: url, title: trimmed, isPrivate: isPrivate)
        if let key, shortTitles?.cached(key) == nil { shortTitles?.prepare(title: trimmed, url: url, isPrivate: isPrivate) }
        fit(animated: false)
    }

    /// Fits the row again: after layout (`width` changed) without animation, or when a short form
    /// arrived with the crossfade. `room`: the title's widest, for a row that sizes the label to
    /// its text (kept for the next fit); nil keeps the last one, or the label's width. True when
    /// the label's text changed.
    @discardableResult
    func fit(animated: Bool, room: CGFloat? = nil) -> Bool {
        guard let label else { return false }
        if let room { self.room = room }
        let font = label.font ?? UIFont.preferredFont(forTextStyle: .subheadline)
        let width = self.room ?? label.bounds.width
        let short = key.flatMap { shortTitles?.cached($0) }
        if let fitted, fitted.text == full, fitted.width == width, fitted.font == font, fitted.short == short {
            return false
        }
        fitted = (full, width, font, short)
        let text = Self.text(full: full, short: short, width: width) { Self.width(of: $0, font: font) }
        if let short, let key, text.cut, short.source == .rules {
            shortTitles?.improve(title: key.title, url: url, isPrivate: isPrivate)
        }
        guard label.text != text.shown else { return false }
        if animated, label.window != nil {
            Signposts.signposter.emitEvent(Signposts.shortTitleShown, "\(short?.source == .model ? "model" : "rules", privacy: .public)")
            Motion.crossfade(label) { label.text = text.shown }
        } else {
            label.text = text.shown
        }
        return true
    }

    /// What a row `room` wide shows for `full` in `font`, from what `shortTitles` holds now: the
    /// same choice `fit` makes, for a place that needs the text before a row lays out (the strip's
    /// combine landing). Reads the cache only; never starts a shortening.
    static func shown(
        full: String, title: String, url: URL?, isPrivate: Bool, shortTitles: ShortTitles?, room: CGFloat, font: UIFont
    ) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let short = trimmed.isEmpty ? nil : shortTitles?.cached(ShortTitleKey(url: url, title: trimmed, isPrivate: isPrivate))
        return text(full: full, short: short, width: room) { width(of: $0, font: font) }.shown
    }

    /// The text a row `width` wide shows for `full`, and whether even that is cut. A width of 0
    /// (not laid out yet) shows `full`.
    nonisolated static func text(
        full: String, short: ShortTitle?, width: CGFloat, measure: (String) -> CGFloat
    ) -> (shown: String, cut: Bool) {
        guard width > 0, measure(full) > width else { return (full, false) }
        guard let short else { return (full, true) }
        let candidates = short.candidates(after: full)
        if let fitting = candidates.first(where: { measure($0) <= width }) { return (fitting, false) }
        return (candidates.last ?? full, true)
    }

    private static func width(of text: String, font: UIFont) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }
}

/// Holds short titles that arrive while a finger is on the list and applies them once it lifts,
/// so a row never changes under the finger.
@MainActor
final class ShortTitleRefresh {
    private var pending = false
    private let isTouching: () -> Bool
    private let apply: () -> Void

    init(isTouching: @escaping () -> Bool, apply: @escaping () -> Void) {
        self.isTouching = isTouching
        self.apply = apply
    }

    /// A short title changed: refit now, or when the finger lifts (looked at every 0.25 s; the
    /// lists have no single "touch ended" moment across scroll, lift, swipe and reorder).
    func changed() {
        guard !pending else { return }
        guard isTouching() else {
            apply()
            return
        }
        pending = true
        waitForLift()
    }

    private func waitForLift() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self else { return }
            if self.isTouching() {
                self.waitForLift()
            } else {
                self.pending = false
                self.apply()
            }
        }
    }
}
#endif
