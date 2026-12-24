#if os(iOS)
import BrowserCore
import UIKit
import UniformTypeIdentifiers

extension UIPasteboard {
    /// Where Copy Link writes: the general pasteboard, or in an isolated test run a private one, so
    /// tests never replace the owner's clipboard. The same rule as WebEngine's `UIPasteboard.plain`
    /// (FeatureUI can't import WebEngine).
    static var plain: UIPasteboard {
        guard TestIsolation.isActive else { return .general }
        return UIPasteboard(name: UIPasteboard.Name(TestIsolation.pasteboardName), create: true) ?? .withUniqueName()
    }

    /// What Paste reads in a composer: always the general pasteboard, the one the text system's
    /// own Paste reads and the edit menu judges by. Reading on the person's Paste changes nothing
    /// of theirs, so an isolated run reads it too.
    static var pasted: UIPasteboard { .general }

    /// Whether Paste would bring a photo or a video. The kinds only, never the content, so iOS
    /// shows no paste alert and nothing is read before the person pastes.
    var holdsMedia: Bool {
        hasImages || contains(pasteboardTypes: [UTType.movie, .mpeg4Movie, .quickTimeMovie].map(\.identifier), inItemSet: nil)
    }
}
#endif
