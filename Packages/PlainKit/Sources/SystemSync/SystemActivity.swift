import Foundation
import PlainShared

/// The command behind an activity the system hands the app: a web page continued from another
/// device (Handoff). Plain puts nothing in Spotlight, so no search result comes back here.
public enum SystemActivity {
    public static func command(from activity: NSUserActivity) -> PlainCommand? {
        if activity.activityType == NSUserActivityTypeBrowsingWeb, let url = activity.webpageURL {
            // Handoff: the user asked for Plain, so the page is never offered to an app.
            return PlainLink.command(from: url).flatMap { if case .open(let page, _) = $0 { .open(page) } else { nil } }
        }
        return nil
    }
}
