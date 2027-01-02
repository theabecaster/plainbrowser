#if canImport(UIKit)
import Foundation
import Network

/// A web server on 127.0.0.1 whose pages come when the test says so (`release`): `/held` answers
/// nothing until then; `/begun` sends its head at once, so the page commits with nothing to draw,
/// and its body then. After `release` both answer whole. `/empty` is a page with nothing in it,
/// `/dropped` ends the connection without an answer, and `pages` are answered at once.
final class HeldPageServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "plain.held-page-server")
    private let lock = NSLock()
    private var waiting: [(NWConnection, String)] = []
    private var isReleased = false
    private var _paths: [String] = []
    private var port: UInt16 = 0
    private var _pages: [String: String] = [:]
    var pages: [String: String] {
        get { lock.withLock { _pages } }
        set { lock.withLock { _pages = newValue } }
    }

    var paths: [String] { lock.withLock { _paths } }

    private static let start = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
    private static let head = "<!doctype html><html><head><title>Held</title></head>"
    private static let body = "<body><h1>Held page</h1><p>Drawn at last.</p></body></html>"

    init() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] in self?.serve($0) }
        let (states, state) = AsyncStream.makeStream(of: NWListener.State.self)
        listener.stateUpdateHandler = { state.yield($0) }
        listener.start(queue: queue)
        for await now in states {
            if case .ready = now { break }
            if case .failed(let error) = now { throw error }
        }
        port = listener.port?.rawValue ?? 0
    }

    func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }

    func release() {
        let held = lock.withLock {
            isReleased = true
            defer { waiting = [] }
            return waiting
        }
        for (connection, rest) in held { finish(connection, rest) }
    }

    func stop() {
        listener.cancel()
        let held = lock.withLock { waiting }
        for (connection, _) in held { connection.cancel() }
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, _, _ in
            guard let self, let data else { return connection.cancel() }
            let words = String(decoding: data, as: UTF8.self).split(separator: " ", maxSplits: 2)
            let path = words.count > 1 ? String(words[1]) : "/"
            lock.withLock { _paths.append(path) }
            if path == "/empty" { return finish(connection, Self.start + "<!doctype html><html><body></body></html>") }
            if path.hasPrefix("/dropped") { return connection.cancel() }
            if let page = pages[path] { return finish(connection, Self.start + page) }
            let begins = path == "/begun"
            if begins { connection.send(content: Data((Self.start + Self.head).utf8), completion: .contentProcessed { _ in }) }
            let rest = begins ? Self.body : Self.start + Self.head + Self.body
            let now = lock.withLock {
                if !isReleased { waiting.append((connection, rest)) }
                return isReleased
            }
            if now { finish(connection, rest) }
        }
    }

    private func finish(_ connection: NWConnection, _ rest: String) {
        connection.send(content: Data(rest.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }
}
#endif
