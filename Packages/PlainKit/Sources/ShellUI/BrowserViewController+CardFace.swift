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

    /// Puts the card's face (`face`: a tab's, in a size) over the page of each of `tabs` that a pane
    /// shows, under the switcher, before the zoom starts. A face still held over a page picked again
    /// before it drew stays.
    func holdCardFaces(of tabs: [TabID], face: (TabID, CGSize) -> UIView) {
        dropCardFaces { shownContainer(of: $0.tabID) == nil || tabs.contains($0.tabID) }
        guard launchUI.cover == nil else { return }
        for id in tabs {
            guard let container = shownContainer(of: id) else { continue }
            let tab = session.tabs.tab(id)
            guard !tab.showsPostFrame else { continue }
            holdCardFace(face(id, container.bounds.size), over: tab, in: container)
        }
    }

    private func holdCardFace(_ face: UIView, over tab: Tab, in container: UIView) {
        face.frame = container.bounds
        putOnTop(face, in: container)
        let hold = PictureHold(
            cover: face, tab: tab, pool: session.pool, shownAt: .now, arrivedAt: .now, limit: tabsUI.cardFaceMaxHold
        )
        let held = CardFaceHold(tabID: tab.id, cover: face, hold: hold)
        tabsUI.cardFaces.append(held)
        hold.run(isCurrent: { [weak self] tab in self?.shownContainer(of: tab.id) != nil }) { [weak self, weak held] reason in
            guard let self, let held, tabsUI.cardFaces.contains(where: { $0 === held }) else { return }
            guard let reason else { return dropCardFaces { $0 === held } }
            held.outcome = reason.rawValue
            fadeCardFacesIfDone()
        }
    }

    /// The pane on screen that holds `tab`'s page.
    private func shownContainer(of tab: TabID) -> UIView? {
        panes.shown.first { session.tabs.panes.indices.contains($0) && session.tabs.panes[$0] == tab }
            .map { panes.slots[$0].container }
    }

    /// The switcher is gone (the zoom rests on the page, or it left another way): the face is what
    /// the person sees now.
    func cardFaceLanded() {
        for held in tabsUI.cardFaces where !held.hasLanded {
            held.hasLanded = true
            held.interval = Signposts.signposter.beginInterval(Signposts.galleryFaceHold, id: Signposts.signposter.makeSignpostID())
        }
        fadeCardFacesIfDone()
    }

    /// Off at once: another tab takes the screen. A split's stay as its other half takes the focus.
    func dropCardFace() {
        dropCardFaces { shownContainer(of: $0.tabID) == nil }
    }

    /// A page was attached to a pane, over what was there: its face goes with it, on top (two panes
    /// that trade places).
    func placeCardFaces() {
        for held in tabsUI.cardFaces {
            guard let container = shownContainer(of: held.tabID) else { continue }
            if held.cover.superview !== container { held.cover.frame = container.bounds }
            putOnTop(held.cover, in: container)
        }
    }

    /// Over the page, but never over the page's own message (no connection, a page that crashed).
    private func putOnTop(_ face: UIView, in container: UIView) {
        container.addSubview(face)
        if let state = engineUI.madePageState, state.superview === container { container.bringSubviewToFront(state) }
    }

    private func dropCardFaces(where isDropped: (CardFaceHold) -> Bool) {
        let dropped = tabsUI.cardFaces.filter(isDropped)
        guard !dropped.isEmpty else { return }
        tabsUI.cardFaces.removeAll { held in dropped.contains { $0 === held } }
        for held in dropped {
            held.hold.cancel()
            held.cover.removeFromSuperview()
            end(held, "dropped")
        }
    }

    /// Both are needed: a page that painted during the zoom shows as it lands, with the same fade.
    private func fadeCardFacesIfDone() {
        for held in tabsUI.cardFaces {
            guard held.hasLanded, let outcome = held.outcome else { continue }
            tabsUI.cardFaces.removeAll { $0 === held }
            end(held, outcome)
            let cover = held.cover
            Motion.animate(Motion.quick, changes: { cover.alpha = 0 }, completion: Motion.ensured(Motion.quickSpring) {
                cover.removeFromSuperview()
            })
        }
    }

    private func end(_ held: CardFaceHold, _ outcome: String) {
        guard let interval = held.interval else { return }
        held.interval = nil
        Signposts.signposter.endInterval(Signposts.galleryFaceHold, interval, "\(outcome)")
    }
}
#endif
