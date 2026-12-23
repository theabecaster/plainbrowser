#if canImport(UIKit)
import BrowserCore
import Darwin
import Foundation
import Network
@testable import ShellUI
import Testing
import UIKit
@testable import WebEngine
import WebKit

/// A page whose process dies each time before it begins ends on the crash message with its
/// Reload, never on an empty tab.
@MainActor
@Suite(.serialized) struct PageCrashLoopTests {
    /// Takes every connection and never answers.
    private final class SilentServer: @unchecked Sendable {
        private let listener: NWListener
        private let lock = NSLock()
        private var connections: [NWConnection] = []
        let url: URL

        init() async throws {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            listener = try NWListener(using: parameters)
            let (states, state) = AsyncStream.makeStream(of: NWListener.State.self)
            listener.stateUpdateHandler = { state.yield($0) }
            let arrived = AsyncStream.makeStream(of: NWConnection.self)
            listener.newConnectionHandler = { arrived.continuation.yield($0) }
            let queue = DispatchQueue(label: "plain.silent-server")
            listener.start(queue: queue)
            for await now in states {
                if case .ready = now { break }
                if case .failed(let error) = now { throw error }
            }
            url = URL(string: "http://127.0.0.1:\(listener.port?.rawValue ?? 0)/silent")!
            listener.newConnectionHandler = { [weak self] connection in
                connection.start(queue: queue)
                self?.lock.withLock { self?.connections.append(connection) }
            }
        }

        func stop() {
            listener.cancel()
            for connection in lock.withLock({ connections }) { connection.cancel() }
        }
    }

    @Test func itEndsOnTheCrashMessage() async throws {
        let server = try await SilentServer()
        defer { server.stop() }
        let world = try await SwitcherNoPaneTests.World.make()
        defer { world.end() }
        let browser = world.browser
        let tab = browser.session.tabs.newTab(url: server.url)
        browser.show(tab)
        let page = try #require(browser.session.pool.existingWebView(for: tab))
        for _ in 0...EngineChoices.crashReloadLimit {
            await world.spin { page.isLoading && (page.value(forKey: "_webProcessIdentifier") as? Int32 ?? 0) > 0 }
            try #require(page.isLoading, "it is asked for again")
            #expect(!browser.engineUI.crashedTabs.contains(tab.id))
            let process = try #require(page.value(forKey: "_webProcessIdentifier") as? Int32)
            // Never 0: that is this process's own group.
            try #require(process > 0)
            #expect(Darwin.kill(process, SIGKILL) == 0)
            await world.spin { (page.value(forKey: "_webProcessIdentifier") as? Int32) != process }
        }
        await world.spin { browser.engineUI.crashedTabs.contains(tab.id) }
        #expect(browser.engineUI.crashedTabs.contains(tab.id))
        #expect(!page.isLoading, "it stops asking")
        let message = try #require(browser.engineUI.madePageState)
        #expect(message.superview === browser.webContainer)
        #expect(!message.isHidden)
        #expect(tab.url == server.url, "Reload has the address that was asked for")
    }
}
#endif
