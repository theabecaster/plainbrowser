import Foundation

/// What Site Comments needs from Messages' account. Reads never use `authorizedData`: they go over
/// `CommentsClient`'s own session.
public protocol SiteCommentsSession {
    var apiBaseURL: URL { get }
    /// The `Plain-Client` header's value, for example `ios/412/1`.
    var clientHeader: String { get }
    /// Any HTTP status is returned; `MessagesError.notSignedIn` and `.offline` are thrown.
    func authorizedData(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

extension MessagesService: SiteCommentsSession {}
