import Foundation

/// What Site Comments needs from Messages' account (docs/research/site-comments.md, section 12):
/// where the API is, and a way to send a signed-in request. Reads never use `authorizedData`:
/// they go over `CommentsClient`'s own session, with no account.
public protocol SiteCommentsSession {
    /// The API host of this build's environment.
    var apiBaseURL: URL { get }
    /// The `Plain-Client` header's value, for example `ios/412/1`.
    var clientHeader: String { get }
    /// Sends `request` with the bound session's `Authorization`. Any HTTP status is returned;
    /// `MessagesError.notSignedIn` and `.offline` are thrown.
    func authorizedData(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

extension MessagesService: SiteCommentsSession {}
