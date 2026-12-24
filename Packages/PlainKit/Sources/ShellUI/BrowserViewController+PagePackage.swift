#if canImport(UIKit)
import BrowserCore
import FeatureUI
import Foundation
import Observation
import PerfSignposts
import UIKit
import WebEngine

// The pill's package glyph (packages-from-page, owner 2026-12-19): on a carrier's tracking page
// with a code in its address, a tap adds that code to Packages, or opens it once saved. The
// address is read off the main thread, once per address (`PackagePages`); nothing of the page's
// content is read for it.

/// The package glyph's state in a window.
@MainActor final class PagePackageUIState {
    /// The last address read and its code (nil: no carrier page with a code).
    var answer: (url: URL?, code: PackageCode?)?
    /// The address being read now, so only the newest read lands.
    var asking: URL?
    /// The model whose saved keys the glyph follows (saved, renamed, removed anywhere).
    weak var followed: PackagesModel?
}

extension BrowserViewController {
    /// The glyph's face for the tab on screen (`ControlRules.pillPackage`).
    func applyPagePackage(onPage: Bool? = nil) {
        let onPage = onPage ?? !isShowingGallery
        guard onPage, let tab = currentTab, !tab.isPrivate, let code = pagePackageCode(for: tab), let model = sheets.packages() else {
            pill.setPackage(.hidden, value: nil)
            return
        }
        followSavedPackages(model)
        // Until the saved packages are read, a saved code would look unsaved: nothing yet.
        guard model.isLoaded else {
            pill.setPackage(.hidden, value: nil)
            return
        }
        let saved = model.savedKeys.contains(code.key)
        let face = rules.pillPackage(saved ? .saved : .unsaved)
        // VoiceOver: the saved package's name, else the carrier the code is for.
        let value = saved ? (model.package(forKey: code.key)?.name ?? code.carrier.name) : code.carrier.name
        pill.setPackage(face, value: value)
    }

    /// The code the tab's address tracks, from the last read; a new address starts a read off
    /// the main thread and lands through `applyPagePackage`. While it reads, the last answer stands
    /// for a page of the same site, so moving between a carrier's pages never blinks the glyph;
    /// a tap only ever takes the answer for the address on screen (`pagePackageTapped`).
    private func pagePackageCode(for tab: WebEngine.Tab) -> PackageCode? {
        let url = tab.url
        if let answer = pagePackageUI.answer, answer.url == url { return answer.code }
        guard let url else {
            pagePackageUI.answer = (nil, nil)
            pagePackageUI.asking = nil
            return nil
        }
        if pagePackageUI.asking != url { readPagePackage(url) }
        guard let answer = pagePackageUI.answer, let host = answer.url?.host(), host == url.host() else { return nil }
        return answer.code
    }

    private func readPagePackage(_ url: URL) {
        pagePackageUI.asking = url
        let interval = Signposts.signposter.beginInterval(Signposts.packagePageRead)
        Task { [weak self] in
            let code = await Task.detached(priority: .userInitiated) { PackagePages.code(in: url) }.value
            Signposts.signposter.endInterval(Signposts.packagePageRead, interval, "\(code?.carrier.rawValue ?? "none", privacy: .public)")
            guard let self, self.pagePackageUI.asking == url else { return }
            self.pagePackageUI.asking = nil
            self.pagePackageUI.answer = (url, code)
            self.applyPagePackage()
        }
    }

    /// Saved, renamed or removed (here, in a chat, or by iCloud): the glyph follows at once.
    private func followSavedPackages(_ model: PackagesModel) {
        guard pagePackageUI.followed !== model else { return }
        pagePackageUI.followed = model
        trackSavedPackages(model)
    }

    private func trackSavedPackages(_ model: PackagesModel) {
        withObservationTracking {
            _ = model.isLoaded
            _ = model.savedKeys
            _ = model.packages
        } onChange: { [weak self, weak model] in
            Task { @MainActor in
                guard let self, let model, self.pagePackageUI.followed === model else { return }
                self.trackSavedPackages(model)
                self.applyPagePackage()
            }
        }
    }

    /// The code the page on screen tracks, read for this very address (never an older page's).
    var pagePackageOnScreen: PackageCode? {
        guard let tab = currentTab, !tab.isPrivate, let answer = pagePackageUI.answer, answer.url == tab.url else { return nil }
        return answer.code
    }

    /// The glyph tapped: Add Package with the page's code and carrier filled in and the name
    /// focused, or the saved package.
    func pagePackageTapped() {
        guard presentedViewController == nil, let tab = currentTab, let code = pagePackageOnScreen, let model = sheets.packages(),
              model.isLoaded
        else { return }
        if model.savedKeys.contains(code.key) {
            Signposts.signposter.emitEvent(Signposts.packagePagePill, "saved")
            showPackage(key: code.key, from: "pill")
        } else {
            Signposts.signposter.emitEvent(Signposts.packagePagePill, "add")
            showPackages(opening: nil, adding: PackageAddSeed(code: code, sourceURL: tab.url, sourceTitle: tab.title))
        }
    }
}
#endif
