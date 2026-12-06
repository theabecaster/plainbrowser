import Foundation
import Messages
import MessagesCore

/// One person the server named for a heard token (wire §8A). The card is still sealed.
public struct NearbyEntry: Equatable, Sendable {
    public var id: Data
    public var accountID: String
    public var handle: String
    public var card: Data

    public init(id: Data, accountID: String, handle: String, card: Data) {
        self.id = id
        self.accountID = accountID
        self.handle = handle
        self.card = card
    }
}

public enum NearbyFailure: Error, Equatable, Sendable {
    case offline
    /// The server no longer counts this phone as on the view (its token expired): publish again.
    case notOnView
    /// The id is someone else's: a new token.
    case taken
    case rateLimited(seconds: Int)
    case notSignedIn
    case server
}

/// The server's side of People Nearby: publish this phone's token, ask about heard ones, end.
public protocol NearbyDirectory: Sendable {
    func publish(id: Data, card: Data) async throws(NearbyFailure)
    func resolve(_ ids: [Data]) async throws(NearbyFailure) -> [NearbyEntry]
    /// The view closed, or this id was never advertised. Best effort: the token expires by itself.
    func end(id: Data) async
}

/// Messages' signed-in session, as People Nearby uses it.
public protocol NearbyAPI: Sendable {
    var apiBaseURL: URL { get }
    var clientHeader: String { get }
    func authorizedData(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

extension MessagesService: NearbyAPI {}

/// `PUT /v1/nearby`, `POST /v1/nearby/resolve` and `DELETE /v1/nearby` over Messages' session.
public struct NearbyServerDirectory: NearbyDirectory {
    let api: any NearbyAPI

    public init(api: any NearbyAPI) { self.api = api }

    public func publish(id: Data, card: Data) async throws(NearbyFailure) {
        _ = try await send("PUT", "/v1/nearby", ["id": Base64URL.encode(id), "card": Base64URL.encode(card)])
    }

    public func resolve(_ ids: [Data]) async throws(NearbyFailure) -> [NearbyEntry] {
        let data = try await send("POST", "/v1/nearby/resolve", ["ids": ids.map { Base64URL.encode($0) }])
        struct Answer: Decodable {
            struct Person: Decodable {
                var id: String
                var account_id: String
                var handle: String
                var card: String
            }
            var people: [Person]
        }
        guard let answer = try? JSONDecoder().decode(Answer.self, from: data) else { throw .server }
        return answer.people.compactMap { p in
            guard let id = Base64URL.decode(p.id), let card = Base64URL.decode(p.card) else { return nil }
            return NearbyEntry(id: id, accountID: p.account_id.lowercased(), handle: p.handle, card: card)
        }
    }

    public func end(id: Data) async {
        _ = try? await send("DELETE", "/v1/nearby/" + Base64URL.encode(id), nil)
    }

    private func send(_ method: String, _ path: String, _ body: [String: Any]?) async throws(NearbyFailure) -> Data {
        var request = URLRequest(url: api.apiBaseURL.appending(path: path))
        request.httpMethod = method
        request.timeoutInterval = 15
        request.setValue(api.clientHeader, forHTTPHeaderField: "Plain-Client")
        request.httpShouldHandleCookies = false
        if let body {
            guard let data = try? JSONSerialization.data(withJSONObject: body) else { throw .server }
            request.httpBody = data
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await api.authorizedData(for: request)
        } catch let error as MessagesError {
            switch error {
            case .notSignedIn: throw .notSignedIn
            case .offline: throw .offline
            case .rateLimited(let wait): throw .rateLimited(seconds: max(1, Int(wait.rounded(.up))))
            default: throw .server
            }
        } catch let error as URLError where [.notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost, .timedOut].contains(error.code) {
            throw .offline
        } catch {
            throw .server
        }
        guard (200..<300).contains(response.statusCode) else { throw Self.failure(response, data) }
        return data
    }

    static func failure(_ response: HTTPURLResponse, _ data: Data) -> NearbyFailure {
        let code = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
        switch (response.statusCode, code) {
        case (401, _): return .notSignedIn
        case (403, "not_allowed"?): return .notOnView
        case (409, "exists"?): return .taken
        case (429, _):
            let wait = Int(response.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 60
            return .rateLimited(seconds: max(1, wait))
        default: return .server
        }
    }
}
