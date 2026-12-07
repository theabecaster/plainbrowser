import Foundation
import Network

// The parts of Network.framework People Nearby's Wi-Fi transport uses, behind small protocols so
// the transport's rules (what it does when Local Network is refused, when the alert is still up,
// when a listener dies) run in tests against scripted parts. `BonjourStack.network` is the real
// one; every callback arrives on the queue the part was started on.

/// A browser's or a listener's state, as the transport needs it.
enum BonjourPartState: Equatable, Sendable {
    case ready
    /// Waiting for a network. `denied`: Local Network is off for the app, or its alert is still
    /// up (kDNSServiceErr_PolicyDenied, TN3179).
    case waiting(denied: Bool)
    case failed(denied: Bool)
}

/// One service the browser lists: its instance name and where to reach it.
struct BonjourFound: Sendable {
    var name: String
    var endpoint: NWEndpoint
}

protocol BonjourBrowsing: AnyObject {
    var onState: ((BonjourPartState) -> Void)? { get set }
    var onResults: (([BonjourFound]) -> Void)? { get set }
    func start(queue: DispatchQueue)
    func cancel()
}

protocol BonjourListening: AnyObject {
    var onState: ((BonjourPartState) -> Void)? { get set }
    /// The service is registered: phones around can find it now.
    var onRegistered: (() -> Void)? { get set }
    /// Connections it takes before it stops taking more (topped up each second).
    var connectionLimit: Int { get set }
    func start(queue: DispatchQueue)
    func cancel()
}

/// One bare connection: it either readies (the phone answered) or doesn't.
protocol BonjourProbing: AnyObject {
    /// True: it readied. False: it failed or is waiting.
    var onAnswer: ((Bool) -> Void)? { get set }
    func start(queue: DispatchQueue)
    func cancel()
}

/// Whether the phone is on a local network (Wi-Fi or wired) right now.
protocol BonjourPathWatching: AnyObject {
    var onChange: ((Bool) -> Void)? { get set }
    func start(queue: DispatchQueue)
    func cancel()
}

struct BonjourStack: Sendable {
    var browser: @Sendable () -> any BonjourBrowsing
    /// A listener advertising this name; nil when the system can't make one.
    var listener: @Sendable (_ name: String) -> (any BonjourListening)?
    var probe: @Sendable (NWEndpoint) -> any BonjourProbing
    var path: @Sendable () -> any BonjourPathWatching

    static let network = BonjourStack(
        browser: { NetworkBrowser() },
        listener: { NetworkListener(name: $0) },
        probe: { NetworkProbe(to: $0) },
        path: { NetworkPath() }
    )
}

// MARK: - Network.framework

/// kDNSServiceErr_PolicyDenied: Local Network is off for the app (TN3179).
private let policyDenied: Int32 = -65570

private func isDenied(_ error: NWError) -> Bool {
    if case .dns(let code) = error { code == policyDenied } else { false }
}

private var nearbyParameters: NWParameters {
    let parameters = NWParameters.tcp
    // Apple's peer-to-peer Wi-Fi too: two phones find each other with no shared network.
    parameters.includePeerToPeer = true
    return parameters
}

private final class NetworkBrowser: BonjourBrowsing, @unchecked Sendable {
    var onState: ((BonjourPartState) -> Void)?
    var onResults: (([BonjourFound]) -> Void)?
    private let browser = NWBrowser(for: .bonjour(type: BonjourNearbyTransport.serviceType, domain: nil), using: nearbyParameters)

    func start(queue: DispatchQueue) {
        browser.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: self?.onState?(.ready)
            case .waiting(let error): self?.onState?(.waiting(denied: isDenied(error)))
            case .failed(let error): self?.onState?(.failed(denied: isDenied(error)))
            default: break
            }
        }
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            self?.onResults?(results.compactMap { result in
                guard case .service(let name, _, _, _) = result.endpoint else { return nil }
                return BonjourFound(name: name, endpoint: result.endpoint)
            })
        }
        browser.start(queue: queue)
    }

    func cancel() {
        browser.stateUpdateHandler = nil
        browser.browseResultsChangedHandler = nil
        browser.cancel()
    }
}

private final class NetworkListener: BonjourListening, @unchecked Sendable {
    var onState: ((BonjourPartState) -> Void)?
    var onRegistered: (() -> Void)?
    private let listener: NWListener

    init?(name: String) {
        guard let listener = try? NWListener(using: nearbyParameters) else { return nil }
        listener.service = NWListener.Service(name: name, type: BonjourNearbyTransport.serviceType)
        // A check only needs the handshake: every connection is closed at once, unread.
        listener.newConnectionHandler = { connection in connection.cancel() }
        self.listener = listener
    }

    var connectionLimit: Int {
        get { listener.newConnectionLimit }
        set { listener.newConnectionLimit = newValue }
    }

    func start(queue: DispatchQueue) {
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: self?.onState?(.ready)
            case .waiting(let error): self?.onState?(.waiting(denied: isDenied(error)))
            case .failed(let error): self?.onState?(.failed(denied: isDenied(error)))
            default: break
            }
        }
        listener.serviceRegistrationUpdateHandler = { [weak self] change in
            if case .add = change { self?.onRegistered?() }
        }
        listener.start(queue: queue)
    }

    func cancel() {
        listener.stateUpdateHandler = nil
        listener.serviceRegistrationUpdateHandler = nil
        listener.cancel()
    }
}

private final class NetworkProbe: BonjourProbing, @unchecked Sendable {
    var onAnswer: ((Bool) -> Void)?
    private let connection: NWConnection

    init(to endpoint: NWEndpoint) {
        connection = NWConnection(to: endpoint, using: nearbyParameters)
    }

    func start(queue: DispatchQueue) {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: self?.onAnswer?(true)
            case .waiting, .failed: self?.onAnswer?(false)
            default: break
            }
        }
        connection.start(queue: queue)
    }

    func cancel() {
        connection.stateUpdateHandler = nil
        connection.cancel()
    }
}

private final class NetworkPath: BonjourPathWatching, @unchecked Sendable {
    var onChange: ((Bool) -> Void)?
    private let monitor = NWPathMonitor()

    func start(queue: DispatchQueue) {
        monitor.pathUpdateHandler = { [weak self] path in
            // A local network: Wi-Fi or wired (the simulator's network is the Mac's). Never
            // cellular, where one public address is shared by strangers.
            let local = path.status == .satisfied && (path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet))
            self?.onChange?(local)
        }
        monitor.start(queue: queue)
    }

    func cancel() {
        monitor.pathUpdateHandler = nil
        monitor.cancel()
    }
}
