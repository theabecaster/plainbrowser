import Foundation
import Network
@testable import Nearby

/// Network.framework's parts, scripted: a test says what the system answers and sees what the
/// transport made. Every call lands on the transport's queue, as the real parts' do.
final class ScriptedBonjourStack: @unchecked Sendable {
    final class Browser: BonjourBrowsing, @unchecked Sendable {
        var onState: ((BonjourPartState) -> Void)?
        var onResultsChanged: (() -> Void)?
        var listed: [BonjourFound] = []
        var queue: DispatchQueue?
        func results(limit: Int) -> [BonjourFound] { Array(listed.prefix(limit)) }
        var cancelled = false
        func start(queue: DispatchQueue) { self.queue = queue }
        func cancel() { cancelled = true }
        func say(_ state: BonjourPartState) { queue?.async { self.onState?(state) } }
        func list(_ names: [String]) {
            queue?.async {
                self.listed = names.map { BonjourFound(name: $0, endpoint: .service(name: $0, type: BonjourNearbyTransport.serviceType, domain: "local.", interface: nil)) }
                self.onResultsChanged?()
            }
        }
    }

    final class Listener: BonjourListening, @unchecked Sendable {
        let name: String
        var onState: ((BonjourPartState) -> Void)?
        var onRegistered: (() -> Void)?
        var connectionLimit = 0
        var queue: DispatchQueue?
        var cancelled = false
        init(name: String) { self.name = name }
        func start(queue: DispatchQueue) { self.queue = queue }
        func cancel() { cancelled = true }
        func say(_ state: BonjourPartState) { queue?.async { self.onState?(state) } }
        func register() { queue?.async { self.onRegistered?() } }
    }

    final class Probe: BonjourProbing, @unchecked Sendable {
        var onAnswer: ((Bool) -> Void)?
        let answers: Bool
        init(answers: Bool) { self.answers = answers }
        func start(queue: DispatchQueue) { queue.async { self.onAnswer?(self.answers) } }
        func cancel() {}
    }

    final class Path: BonjourPathWatching, @unchecked Sendable {
        var onChange: ((String?) -> Void)?
        func start(queue: DispatchQueue) { queue.async { self.onChange?("192.168.1.0/24") } }
        func cancel() {}
    }

    private let lock = NSLock()
    private var _browsers: [Browser] = []
    private var _listeners: [Listener] = []
    /// Names whose probe connects.
    var answering: Set<String> = []

    var browsers: [Browser] { lock.withLock { _browsers } }
    var listeners: [Listener] { lock.withLock { _listeners } }

    var stack: BonjourStack {
        BonjourStack(
            browser: { [self] in
                let browser = Browser()
                lock.withLock { _browsers.append(browser) }
                return browser
            },
            listener: { [self] name in
                let listener = Listener(name: name)
                lock.withLock { _listeners.append(listener) }
                return listener
            },
            probe: { [self] endpoint in
                guard case .service(let name, _, _, _) = endpoint else { return Probe(answers: false) }
                return Probe(answers: lock.withLock { answering.contains(name) })
            },
            path: { Path() }
        )
    }
}
