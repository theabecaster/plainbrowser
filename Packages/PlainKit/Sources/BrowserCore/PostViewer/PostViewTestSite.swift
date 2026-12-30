import Foundation

#if DEBUG
/// A local stand-in for the platforms in UI tests (Debug builds, `-PlainPostViewTestSite
/// <origin>`): `<origin>/post/<platform host>/<path>` is that platform's post address, and
/// `<origin>/embed/<platform>/<id>` its embed. Nil everywhere but an isolated UI test run.
public enum PostViewTestSite {
    /// `http://localhost:<port>`, without a trailing slash.
    nonisolated(unsafe) public static var origin: String?

    static func platformURL(for url: URL) -> URL? {
        guard let origin, url.absoluteString.hasPrefix(origin + "/post/") else { return nil }
        return URL(string: "https://" + url.absoluteString.dropFirst(origin.count + "/post/".count))
    }

    static func testURL(for url: URL) -> URL? {
        guard let origin, let host = url.host() else { return nil }
        var rest = url.path()
        if let query = url.query() { rest += "?" + query }
        return URL(string: "\(origin)/post/\(host)\(rest)")
    }
}
#endif
