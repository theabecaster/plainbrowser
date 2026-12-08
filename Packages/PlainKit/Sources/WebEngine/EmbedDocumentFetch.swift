import BrowserCore
import Foundation

/// Reads an embed's document for `EmbedDocumentCheck`: one GET of the address the embed itself
/// loads, with nothing of the user's (an ephemeral session: no cookies, no cache, no credentials)
/// and the Referer the embed gets from Plain's host page. Redirects stay on the platform's own
/// site over https; the read stops at `embedDocumentMaxBytes` and ends within
/// `embedDocumentTimeout` whatever the server does. Off the main thread; only when Post View
/// opens a Facebook video or a Threads post.
enum EmbedDocumentFetch {
    /// Whether the document shows the post. A failed read (offline, a timeout, a redirect away,
    /// a document too large) says yes: the embed's own signs decide then, as for other sites.
    @concurrent
    static func showsPost(_ url: URL, platform: SocialLink.Platform) async -> Bool {
        guard EmbedDocumentCheck.mayFollow(url, on: platform) else { return true }
        return await withTaskGroup(of: Bool?.self) { group in
            group.addTask { await read(url, platform: platform) }
            group.addTask {
                try? await Task.sleep(for: .seconds(EngineChoices.embedDocumentTimeout))
                return nil
            }
            // The first answer wins: the read's, or the deadline's (nil: shows).
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? true
        }
    }

    private static func read(_ url: URL, platform: SocialLink.Platform) async -> Bool {
        var request = URLRequest(url: url, timeoutInterval: EngineChoices.embedDocumentTimeout)
        request.setValue("https://\(EngineChoices.plainHost)/", forHTTPHeaderField: "Referer")
        let limit = EngineChoices.embedDocumentMaxBytes
        guard let (bytes, response) = try? await session.bytes(for: request, delegate: RedirectGuard(platform: platform)),
              (response as? HTTPURLResponse)?.statusCode == 200, response.expectedContentLength <= Int64(limit)
        else { return true }
        var data = Data()
        do {
            for try await byte in bytes {
                data.append(byte)
                if data.count > limit { return true }
            }
        } catch {
            return true
        }
        return EmbedDocumentCheck.showsPost(String(decoding: data, as: UTF8.self), on: platform)
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpAdditionalHeaders = ["User-Agent": EngineChoices.embedDocumentUserAgent]
        return URLSession(configuration: configuration)
    }()
}

/// Follows a redirect only to the platform's own site over https (`EmbedDocumentCheck.mayFollow`).
private final class RedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
    let platform: SocialLink.Platform

    init(platform: SocialLink.Platform) {
        self.platform = platform
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        EmbedDocumentCheck.mayFollow(request.url, on: platform) ? request : nil
    }
}
