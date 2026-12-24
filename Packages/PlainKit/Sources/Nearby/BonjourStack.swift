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
    /// The list changed. Nothing is read here: a list that changes all the time is read at
    /// most once a second (`results`), so a flood of fake services costs one read a second.
    var onResultsChanged: (() -> Void)? { get set }
    /// The list now, at most `limit` services.
    func results(limit: Int) -> [BonjourFound]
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

/// The local network the phone is on right now (Wi-Fi or wired, not a phone's hotspot): its
/// subnet, as "192.168.1.0/24" or an IPv6 /64; nil when there is none.
protocol BonjourPathWatching: AnyObject {
    var onChange: ((String?) -> Void)? { get set }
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
    var onResultsChanged: (() -> Void)?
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
        browser.browseResultsChangedHandler = { [weak self] _, _ in self?.onResultsChanged?() }
        browser.start(queue: queue)
    }

    func results(limit: Int) -> [BonjourFound] {
        var found: [BonjourFound] = []
        for result in browser.browseResults {
            guard found.count < limit else { break }
            guard case .service(let name, _, _, _) = result.endpoint else { continue }
            found.append(BonjourFound(name: name, endpoint: result.endpoint))
        }
        return found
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
    var onChange: ((String?) -> Void)?
    private let monitor = NWPathMonitor()

    func start(queue: DispatchQueue) {
        monitor.pathUpdateHandler = { [weak self] path in
            // A local network: Wi-Fi or wired (the simulator's network is the Mac's). Never
            // cellular or a phone's hotspot, where one public address is shared by strangers.
            guard path.status == .satisfied, !path.isExpensive else { return (self?.onChange?(nil)) ?? () }
            let local = path.availableInterfaces.filter { $0.type == .wifi || $0.type == .wiredEthernet }.map(\.name)
            self?.onChange?(local.lazy.compactMap(Self.subnet).first)
        }
        monitor.start(queue: queue)
    }

    func cancel() {
        monitor.pathUpdateHandler = nil
        monitor.cancel()
    }

    /// The interface's IPv4 subnet ("192.168.1.0/24"), else its global IPv6 /64, from getifaddrs.
    static func subnet(of interface: String) -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        var v6: String?
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let a = entry.pointee
            guard String(cString: a.ifa_name) == interface, let address = a.ifa_addr else { continue }
            switch Int32(address.pointee.sa_family) {
            case AF_INET:
                guard let mask = a.ifa_netmask else { continue }
                let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
                let m = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
                let net = ip & m
                return "\(net >> 24).\(net >> 16 & 255).\(net >> 8 & 255).\(net & 255)/\(m.nonzeroBitCount)"
            case AF_INET6:
                let bytes = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { p in
                    withUnsafeBytes(of: p.pointee.sin6_addr) { Array($0) }
                }
                // Global unicast only (2000::/3): never the link-local fe80::/10.
                guard bytes[0] & 0xE0 == 0x20 else { continue }
                v6 = v6 ?? bytes.prefix(8).map { String(format: "%02x", $0) }.joined() + "::/64"
            default: continue
            }
        }
        return v6
    }
}
