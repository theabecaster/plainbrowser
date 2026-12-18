#if canImport(UIKit)
import BrowserCore
import FeatureUI
import Foundation
import PerfSignposts
import UIKit

// Saved packages (docs/research/tracking-codes.md): one model per window profile, owned by
// `FeatureSheets`, handed to Messages' conversations (strips and the naming card).

extension BrowserViewController {
    func wirePackages() {
        sheets.packagesChanged = { [weak self] model in self?.packagesDidChange(model) }
    }

    /// The window's profile (or its database) changed: Messages' strips follow its packages.
    func packagesDidChange(_ model: PackagesModel?) {
        messagesUI.surface?.packages = model
        sidePaneUI.controller?.messages?.packages = model
    }

    /// A saved package's detail, by key (from a strip, a menu or the page sheet).
    func showPackage(key: String, from source: StaticString) {
        // Phase (b): the Packages place and its detail.
        _ = key
    }
}
#endif
