#if canImport(UIKit)
import BrowserCore
import DesignSystem
import os
import PerfSignposts
import UIKit
import WebEngine

/// A picked card's face held over its page while that page has not drawn anything: a tab that was
/// asleep, whose web view starts its load at the pick. The zoom lands on it and it stays, so the
/// person sees the card become its page, never a blank sheet between them (`PictureHold`, the
/// launch picture's rules, with an end of its own: `FixedChoices.cardFaceMaxHold`).
@MainActor
final class CardFaceHold {
    let tabID: TabID
    let cover: UIView
    let hold: PictureHold
    /// The zoom is over: the face is what shows.
    fileprivate var hasLanded = false
    /// The page can take over (it painted, failed, or was given up on).
    fileprivate var outcome: String?
    fileprivate var interval: OSSignpostIntervalState?

    fileprivate init(tabID: TabID, cover: UIView, hold: PictureHold) {
        self.tabID = tabID
        self.cover = cover
        self.hold = hold
    }
}

extension BrowserViewController {
    /// Whether `id`'s page has to start again when it is picked: nothing of it can be on screen as
    /// the zoom lands. (A new tab's start screen is its page; a post frame draws its own face.)
    func isAsleep(_ id: TabID) -> Bool {
        guard !session.tabs.isEmpty(id) else { return false }
        guard let tab = session.tabs.existingTab(id) else { return true }
        return !tab.showsPostFrame && !(tab.tier == .live && session.pool.hasWebView(for: tab))
    }

    /// Puts `face` over `tab`'s page, under the switcher, before the zoom starts.
    func holdCardFace(_ face: UIView, over tab: Tab) {
        dropCardFace()
        guard currentTab === tab, !tab.showsPostFrame, launchUI.cover == nil else { return }
        face.frame = webContainer.bounds
        webContainer.addSubview(face)
        // The page's own message (no connection, a page that crashed) is never under it.
        if let state = engineUI.madePageState { webContainer.bringSubviewToFront(state) }
        let hold = PictureHold(
            cover: face, tab: tab, pool: session.pool, shownAt: .now, arrivedAt: .now, limit: FixedChoices.cardFaceMaxHold
        )
        let held = CardFaceHold(tabID: tab.id, cover: face, hold: hold)
        tabsUI.cardFace = held
        hold.run(isCurrent: { [weak self] tab in self?.currentTab === tab }) { [weak self, weak held] reason in
            guard let self, let held, tabsUI.cardFace === held else { return }
            guard let reason else { return dropCardFace() }
            held.outcome = reason.rawValue
            fadeCardFaceIfDone()
        }
    }

    /// The switcher is gone (the zoom rests on the page, or it left another way): the face is what
    /// the person sees now.
    func cardFaceLanded() {
        guard let held = tabsUI.cardFace, !held.hasLanded else { return }
        held.hasLanded = true
        held.interval = Signposts.signposter.beginInterval(Signposts.galleryFaceHold, id: Signposts.signposter.makeSignpostID())
        fadeCardFaceIfDone()
    }

    /// Off at once: another tab takes the screen.
    func dropCardFace() {
        guard let held = tabsUI.cardFace else { return }
        tabsUI.cardFace = nil
        held.hold.cancel()
        held.cover.removeFromSuperview()
        end(held, "dropped")
    }

    /// Both are needed: a page that painted during the zoom shows as it lands, with the same fade.
    private func fadeCardFaceIfDone() {
        guard let held = tabsUI.cardFace, held.hasLanded, let outcome = held.outcome else { return }
        tabsUI.cardFace = nil
        end(held, outcome)
        let cover = held.cover
        Motion.animate(Motion.quick, changes: { cover.alpha = 0 }, completion: Motion.ensured(Motion.quickSpring) {
            cover.removeFromSuperview()
        })
    }

    private func end(_ held: CardFaceHold, _ outcome: String) {
        guard let interval = held.interval else { return }
        held.interval = nil
        Signposts.signposter.endInterval(Signposts.galleryFaceHold, interval, "\(outcome)")
    }
}
#endif
