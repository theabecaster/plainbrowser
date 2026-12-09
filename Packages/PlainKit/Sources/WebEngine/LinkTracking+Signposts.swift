import BrowserCore
import Foundation
import PerfSignposts

extension LinkTracking {
    /// `cleaned(url, for:)`, with a signpost when something went (`place`: "copy", "share", "open").
    nonisolated public static func cleanedNoting(_ url: URL, for use: Use, at place: String) -> URL {
        let clean = cleaned(url, for: use)
        if clean != url { Signposts.signposter.emitEvent(Signposts.linkTrackingRemoved, "\(place, privacy: .public)") }
        return clean
    }
}
