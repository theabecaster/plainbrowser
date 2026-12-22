#if canImport(UIKit)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit

// MARK: - A split as one tab entry (docs/research/split-tab-entry.md)

extension BrowserViewController {
    /// A tab dragged to a new place in the strip or the sidebar: a step toward the drag-to-split
    /// tip, shown over the list the drag landed in.
    func tabDraggedInList() {
        let list = [duo.sidebar?.view, duo.strip?.view].compactMap { $0 }.first { $0.window != nil && !$0.isHidden && $0.alpha > 0 }
        tabsUI.splitTip.tabDragged(in: list, browser: self)
    }

    /// Separate Tabs, from a split's entry in the strip or the sidebar: its two tabs are tabs of
    /// their own again. When the split is on screen, the focused page takes the window.
    func separateSplit(_ id: UUID) {
        let pair = session.tabs.splits(private: showsPrivateMode).first { $0.id == id }
        applySeparate(id)
        // ⌘Z or a shake puts them back together, as an entry (owner, 2026-12-02); ⇧⌘Z parts them
        // again.
        if let pair, pair.tabs.count == 2 {
            let (left, right, focused) = (pair.tabs[0], pair.tabs[1], pair.focused)
            registerUndoSplitChange(
                String(localized: "Separate Tabs"),
                back: { browser in
                    guard browser.session.tabs.pair(left, right, focused: focused, show: false) else { return false }
                    browser.settlePanesWithStore()
                    browser.tabsDidChange()
                    return true
                },
                // Only that pair: the other half may have been given another page since.
                forth: { browser in
                    guard let split = browser.session.tabs.split(of: left), split.tabs.contains(right) else { return false }
                    return browser.applySeparate(containing: left)
                }
            )
        }
    }

    /// Separates the split, with the panes' motion; no undo of its own.
    private func applySeparate(_ id: UUID) {
        Signposts.signposter.emitEvent(Signposts.splitSeparate)
        if isEditingAddress { endAddressEditing() }
        let collapse = beginPaneCollapse()
        session.tabs.separate(id)
        settlePanesWithStore()
        updatePageInsets()
        tabsDidChange()
        collapse?()
    }

    /// An undo or a redo: the split is a new one each time the two pair, so it is found by a tab.
    /// False when the tab is in no split any more.
    private func applySeparate(containing tab: TabID) -> Bool {
        guard let split = session.tabs.split(of: tab) else { return false }
        applySeparate(split.id)
        return true
    }

    /// A tab dragged onto another's row in the sidebar (owner, 2026-12-02: "hover a tab over
    /// another one and make them one split session"), or VoiceOver's Split With: `target` keeps
    /// its place as the left pane, `tab` joins it as the right one, focused (it is the one the
    /// user carried, and Open in Other Pane puts its tab there too), and the split shows. False
    /// when the two can't be one split (D9, F14, a split already): nothing changes.
    @discardableResult
    func combineTabs(_ tab: TabID, onto target: TabID) -> Bool {
        guard applyCombine(tab, onto: target) else { return false }
        // The tab carried lands in the right pane, which the side pane covers: it closes for it,
        // as for Open in Other Pane (owner, 2026-12-10, "Show the page").
        givePageItsRoom(for: .otherPane, cause: .user)
        // ⌘Z parts them; ⇧⌘Z joins them again.
        registerUndoSplitChange(
            String(localized: "Split Tabs"),
            back: { browser in browser.applySeparate(containing: tab) },
            forth: { browser in browser.applyCombine(tab, onto: target) }
        )
        return true
    }

    /// Open in Other Pane from a tab's menu (a sidebar row, a strip tab, a switcher card). When it
    /// starts a split, ⌘Z parts it, back to the page that was on screen, and ⇧⌘Z joins it again,
    /// as a drag's combine (Split Tabs). Over a split already on screen it only changes the other
    /// pane's page, which has no undo.
    func openInOtherPaneFromMenu(_ id: TabID, cause: PaneCause) {
        let wasSplit = isSplit
        let before = currentTab?.id
        openInOtherPane(session.tabs.tab(id), cause: cause)
        guard !wasSplit, let split = session.tabs.split(of: id), split.tabs.count == 2 else { return }
        let (left, right, focused) = (split.tabs[0], split.tabs[1], split.focused)
        registerUndoSplitChange(
            String(localized: "Split Tabs"),
            back: { browser in
                guard browser.applySeparate(containing: id) else { return false }
                if let before, browser.currentTab?.id != before, browser.session.tabs.entry(before) != nil {
                    browser.show(browser.session.tabs.tab(before))
                }
                return true
            },
            forth: { browser in browser.applyPair(left, right, focused: focused) }
        )
    }

    /// Pairs the two and shows the split, with the panes' motion; no undo of its own.
    @discardableResult
    private func applyCombine(_ tab: TabID, onto target: TabID) -> Bool {
        applyPair(target, tab, focused: 1)
    }

    /// Pairs `left` and `right` as one split, `focused` the half with the focus, and shows it, with
    /// the panes' motion; no undo of its own.
    @discardableResult
    private func applyPair(_ left: TabID, _ right: TabID, focused: Int) -> Bool {
        guard canSplit else { return false }
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.splitOpen, id: signposter.makeSignpostID(), "combine")
        defer { signposter.endInterval(Signposts.splitOpen, interval) }
        if isEditingAddress { endAddressEditing() }
        let expand = beginPaneExpand()
        let focusBefore = session.tabs.focusedPane
        guard session.tabs.pair(left, right, focused: focused, show: true) else { return false }
        reconcilePanes(focusBefore: focusBefore)
        updatePageInsets()
        expand?()
        return true
    }

    /// The other tabs `tab` could become one split with now (VoiceOver's Split With): the shown
    /// list's tabs of no split, of its mode and the window's profile, not `tab`.
    func combineCandidates(for tab: TabID) -> [TabID] {
        guard canSplit, session.tabs.split(of: tab) == nil, let entry = session.tabs.entry(tab) else { return [] }
        return session.tabs.entries(private: entry.isPrivate, profile: entry.profileID).map(\.id).filter { id in
            id != tab && session.tabs.split(of: id) == nil
        }
    }

    /// One undo for a change of a split from the list (combine, separate), with its redo, on the
    /// browser's undo manager, as a close's: ⌘Z, ⇧⌘Z, a shake or the Edit menu (`SplitUndo`).
    private func registerUndoSplitChange(
        _ name: String, back: @escaping @MainActor (BrowserViewController) -> Bool,
        forth: @escaping @MainActor (BrowserViewController) -> Bool
    ) {
        SplitUndo.register(on: gestureUI.closeUndo, target: self, name: name, back: back, forth: forth)
        claimKeyFocusIfFree()
    }

    /// Call before a change that may open a split (a tab dragged onto another's row); run what
    /// it returns after the panes follow the store. The mirror of `beginPaneCollapse`: the page
    /// that was on screen alone narrows from the window to its pane while the other pane slides
    /// in from its own edge, in one short spring. When neither page was on screen, the panes
    /// cross-fade. Under Reduce Motion everything cross-fades.
    func beginPaneExpand() -> (() -> Void)? {
        guard duo.layout?.splitShown == false, view.window != nil, !isShowingGallery else { return nil }
        let host = panes.view
        let alone = currentTab?.id
        let slot = panes.slots[session.tabs.focusedPane].view!
        let from = slot.convert(slot.bounds, to: host)
        let picture = host.snapshotView(afterScreenUpdates: false)
        return { [weak self] in
            guard let self, duo.layout?.splitShown == true, panes.shown.count == 2 else { return }
            view.layoutIfNeeded()
            let ids = panes.shown.map { duo.slotTabs[$0] ?? session.tabs.panes[$0] }
            guard !Motion.prefersCrossfade, let alone, let staying = ids.firstIndex(of: alone) else {
                // Neither page was on screen: the window's picture fades over the new pair.
                guard let picture else { return }
                picture.frame = host.bounds
                picture.isUserInteractionEnabled = false
                picture.tag = Self.panePictureTag
                host.addSubview(picture)
                // An opacity fade: Reduce Motion keeps it.
                UIView.animate(withDuration: Motion.crossfadeDuration, animations: { picture.alpha = 0 }) { _ in
                    picture.removeFromSuperview()
                }
                return
            }
            let stays = panes.slots[panes.shown[staying]].view!
            let arrives = panes.slots[panes.shown[1 - staying]].view!
            guard let container = stays.superview else { return }
            let rest = stays.frame
            let arrivesRest = arrives.frame
            // The arriving pane comes in from the edge it rests against.
            let fromLeading = arrivesRest.midX < rest.midX
            UIView.performWithoutAnimation {
                stays.frame = host.convert(from, to: container)
                arrives.transform = CGAffineTransform(
                    translationX: fromLeading ? -arrivesRest.maxX : container.bounds.width - arrivesRest.minX, y: 0
                )
            }
            Motion.animate(Motion.even(Motion.reflowSpring), changes: {
                stays.frame = rest
                arrives.transform = .identity
            })
        }
    }

    /// Call before a change that may end the split on screen (a half closing, Separate Tabs);
    /// run what it returns after the panes follow the store. If the split then no longer shows,
    /// the page left widens from its pane to the window while a picture of the other pane closes
    /// toward its own edge, in one short spring. Nil when no split is on screen; under Reduce
    /// Motion the picture only fades.
    func beginPaneCollapse() -> (() -> Void)? {
        // Under the private shield nothing is seen to move, and a picture could outlive the shield.
        guard duo.layout?.splitShown == true, view.window != nil, !isShowingGallery, panes.shown.count == 2,
              privateLockUI.shield == nil else { return nil }
        let host = panes.view
        var frames: [TabID: CGRect] = [:]
        var pictures: [TabID: UIView] = [:]
        for index in panes.shown {
            guard let id = duo.slotTabs[index] ?? session.tabs.panes[index] else { continue }
            let slot = panes.slots[index].view!
            frames[id] = slot.convert(slot.bounds, to: host)
            pictures[id] = slot.snapshotView(afterScreenUpdates: false)
        }
        return { [weak self] in
            guard let self, duo.layout?.splitShown == false, let stays = currentTab?.id, let from = frames[stays],
                  let gone = frames.keys.first(where: { $0 != stays }), let goneFrame = frames[gone], let picture = pictures[gone]
            else { return }
            let slot = panes.slots[session.tabs.focusedPane].view!
            guard let container = slot.superview else { return }
            let rest = slot.frame
            picture.frame = goneFrame
            picture.isUserInteractionEnabled = false
            picture.tag = Self.panePictureTag
            host.addSubview(picture)
            // The picture closes toward the edge its pane was on.
            let towardLeading = goneFrame.minX < from.minX
            let closed = CGRect(x: towardLeading ? goneFrame.minX : goneFrame.maxX, y: goneFrame.minY, width: 0, height: goneFrame.height)
            if Motion.prefersCrossfade {
                Motion.animate(Motion.quick, changes: { picture.alpha = 0 }, completion: Motion.ensured(Motion.quickSpring) { picture.removeFromSuperview() })
                return
            }
            UIView.performWithoutAnimation { slot.frame = host.convert(from, to: container) }
            Motion.animate(Motion.even(Motion.reflowSpring), changes: {
                slot.frame = rest
                picture.frame = closed
                picture.alpha = 0
            }, completion: Motion.ensured(Motion.reflowSpring) { picture.removeFromSuperview() })
        }
    }

    /// Pictures of panes still leaving go at once: the window changes mode or leaves the front, and
    /// a private pane's picture must never lie over regular pages or reach the app switcher.
    func dropPanePictures() {
        for picture in panes.view.subviews where picture.tag == Self.panePictureTag {
            picture.layer.removeAllAnimations()
            picture.removeFromSuperview()
        }
    }

    static let panePictureTag = 0x70616E65

    /// Swap Sides, from a split's entry: the panes trade pages when the split is on screen, else
    /// only the entry's halves trade places.
    func swapSplit(_ id: UUID) {
        if session.tabs.shownSplit?.id == id, canSplit {
            swapPanes()
        } else {
            Signposts.signposter.emitEvent(Signposts.splitSwap)
            session.tabs.swapSplit(id)
            tabsDidChange()
        }
    }

    /// Makes the panes on screen match the store after it changed them on its own: a split ended
    /// (a half closed, Separate Tabs), went off screen for another tab, or came back. The layout
    /// shows the store's panes, the focused page sits in the focused pane's slot (its web view
    /// changes parent, no reload), and pages no pane shows leave the screen. Cheap when nothing
    /// changed: the layout compares, and the slots already match.
    /// The tab on screen left the store by a change made in another window (a Reopen there
    /// showed a tab here in place of this window's fallback, which went with no trace): the
    /// store's choice shows, never a tab whose web view the pool let go. Under the switcher it
    /// waits for the switcher to go (`removeGallery`).
    func showStoreChoiceIfCurrentLeft() {
        guard session.tabs.isSessionLoaded, !isShowingGallery, let current = currentTab, session.tabs.entry(current.id) == nil,
              let id = session.tabs.selectedID else { return }
        show(session.tabs.tab(id))
    }

    func settlePanesWithStore() {
        guard isViewLoaded else { return }
        // Every change of the store comes here (a title, a load's progress): a pass only when the
        // panes changed in what the layout reads.
        if needsPaneLayout { updateDuoLayout() }
        showStoreChoiceIfCurrentLeft()
        // A split the store brought back by itself (the tab a closed tab handed its pane to was
        // a half of one): its focused half is the page the bar acts on.
        if session.tabs.isSessionLoaded, session.tabs.shownSplit != nil, let id = session.tabs.selectedID,
           currentTab?.id != id {
            show(session.tabs.tab(id))
        }
        let focused = session.tabs.focusedPane
        if let current = currentTab, session.tabs.selectedID == current.id, duo.slotTabs[focused] != current.id {
            session.pool.attach(current, to: webContainer)
            record(current.id, inSlot: focused)
            updatePageState()
            updatePageInsets()
            focusDidChange()
        }
        syncPanes()
    }
}
#endif
