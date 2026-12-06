import BrowserCore
import Foundation
import MessagesCore
import Network

/// People Nearby over Wi-Fi (docs/research/nearby.md): this phone advertises Plain's Bonjour
/// service under its token and browses for the service, on the Wi-Fi network and on Apple's
/// peer-to-peer Wi-Fi, both only while the Passport's nearby view is open and the app is in
/// front. Bonjour on Network.framework, not Bluetooth (WebKit turns off a browser's page scripts
/// when its Info.plist has a Bluetooth usage string) and not Multipeer Connectivity (deprecated
/// in iOS 27, and its peer name and discovery info would add nothing the token doesn't carry).
///
/// What anyone around can see is the service's instance name: a random 22-character token,
/// never a handle or an account id. No TXT record. Bonjour keeps a phone that walked off in its
/// list for minutes, so a found phone counts as here only while it answers a bare connection
/// (a handshake, no data) every `nearbyProbeInterval`; those checks are bounded in count and time.
public final class BonjourNearbyTransport: NearbyTransport, @unchecked Sendable {
    /// Plain's People Nearby service. Info.plist must list it under NSBonjourServices: iOS
    /// refuses to advertise or browse a type it doesn't list.
    public static let serviceType = "_plain-nearby._tcp"
    /// Set once the person has continued past the explanation: iOS has asked, or will on start.
    static let askedKey = "PlainNearbyLocalNetworkAsked"
    /// kDNSServiceErr_PolicyDenied: Local Network is off for the app (TN3179).
    static let policyDenied: Int32 = -65570

    /// True when this app may use the service: the Local Network usage string and the service
    /// in NSBonjourServices are both in its Info.plist.
    public static func isAvailable(in bundle: Bundle = .main) -> Bool {
        bundle.object(forInfoDictionaryKey: "NSLocalNetworkUsageDescription") != nil
            && (bundle.object(forInfoDictionaryKey: "NSBonjourServices") as? [String])?.contains(serviceType) == true
    }

    private struct Peer {
        /// Where the browser found it: one per interface (Wi-Fi, peer-to-peer Wi-Fi).
        var endpoints: [NWEndpoint]
        var lastProbe: TimeInterval = -.infinity
        var probe: NWConnection?
        var attempt = 0
    }

    private let defaults: UserDefaults
    // Everything below is confined to `queue`.
    private let queue = DispatchQueue(label: "dev.abrahamgonzalez.plainbrowser.nearby", qos: .userInitiated)
    private var events: (@MainActor @Sendable (NearbyTransportEvent) -> Void)?
    private var browser: NWBrowser?
    private var listener: NWListener?
    private var broadcast: String?
    /// This phone's own names this session: the browser finds them too, and a rotated one can
    /// linger, so they are never checked or heard.
    private var ownNames: [String] = []
    private var peers: [String: Peer] = [:]
    private var attempts = 0
    private var timer: DispatchSourceTimer?
    private var lastRadio: NearbyRadio?

    /// - Parameter defaults: where the "asked" mark lives.
    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// iOS has no call that says whether Local Network is allowed (TN3179): the explanation shows
    /// until the person has continued once, and a refusal shows up as `.radio(.unauthorized)`.
    public var authorization: NearbyAuthorization {
        defaults.bool(forKey: Self.askedKey) ? .allowed : .notDetermined
    }

    public func start(_ events: @escaping @MainActor @Sendable (NearbyTransportEvent) -> Void) {
        defaults.set(true, forKey: Self.askedKey)
        queue.async { [self] in
            self.events = events
            guard browser == nil else { return }
            lastRadio = nil
            startBrowser()
            applyAdvertising()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(200))
            timer.setEventHandler { [weak self] in self?.probeDue() }
            timer.resume()
            self.timer = timer
        }
    }

    public func advertise(_ broadcast: String?) {
        queue.async { [self] in
            self.broadcast = broadcast
            if let broadcast, !ownNames.contains(broadcast) {
                ownNames.append(broadcast)
                if ownNames.count > 8 { ownNames.removeFirst() }
            }
            applyAdvertising()
        }
    }

    public func stop() {
        queue.async { [self] in
            timer?.cancel()
            timer = nil
            browser?.cancel()
            browser = nil
            listener?.cancel()
            listener = nil
            for peer in peers.values { peer.probe?.cancel() }
            peers.removeAll()
            ownNames.removeAll()
            events = nil
            broadcast = nil
            lastRadio = nil
        }
    }

    // MARK: On the queue

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private var isStarted: Bool { events != nil }

    private func emit(_ event: NearbyTransportEvent) {
        guard let events else { return }
        // In order, on the main actor.
        DispatchQueue.main.async { MainActor.assumeIsolated { events(event) } }
    }

    private func report(_ radio: NearbyRadio) {
        guard radio != lastRadio else { return }
        lastRadio = radio
        if radio != .ready { dropPeers() }
        emit(.radio(radio))
    }

    private static func isPolicyDenied(_ error: NWError) -> Bool {
        if case .dns(let code) = error { code == policyDenied } else { false }
    }

    private static var parameters: NWParameters {
        let parameters = NWParameters.tcp
        // Apple's peer-to-peer Wi-Fi too: two phones find each other with no shared network.
        parameters.includePeerToPeer = true
        return parameters
    }

    private func startBrowser() {
        let browser = NWBrowser(for: .bonjour(type: Self.serviceType, domain: nil), using: Self.parameters)
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            guard let self, let browser, browser === self.browser else { return }
            browserChanged(state)
        }
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            guard let self, let browser, browser === self.browser else { return }
            found(results)
        }
        self.browser = browser
        browser.start(queue: queue)
    }

    private func browserChanged(_ state: NWBrowser.State) {
        switch state {
        case .ready:
            report(.ready)
        case .waiting(let error):
            // Waiting for a network: Wi-Fi is off, or Local Network was refused.
            report(Self.isPolicyDenied(error) ? .unauthorized : .off)
        case .failed(let error):
            if Self.isPolicyDenied(error) { return report(.unauthorized) }
            // Anything else (the network changed under it): a fresh browser a moment later.
            browser?.cancel()
            browser = nil
            dropPeers()
            queue.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self, isStarted, browser == nil else { return }
                startBrowser()
            }
        case .setup, .cancelled:
            break
        @unknown default:
            break
        }
    }

    private func applyAdvertising() {
        guard isStarted else { return }
        guard let broadcast else {
            listener?.cancel()
            listener = nil
            return
        }
        let service = NWListener.Service(name: broadcast, type: Self.serviceType)
        if let listener {
            // A rotated token: the old name is withdrawn and the new one registered.
            if listener.service != service { listener.service = service }
            return
        }
        guard let listener = try? NWListener(using: Self.parameters) else { return report(.unsupported) }
        listener.service = service
        // A check only needs the handshake: every connection is closed at once, unread.
        listener.newConnectionHandler = { connection in connection.cancel() }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, listener === self.listener else { return }
            switch state {
            case .waiting(let error) where Self.isPolicyDenied(error), .failed(let error) where Self.isPolicyDenied(error):
                report(.unauthorized)
            case .failed:
                // Advertised again a moment later, under the current token.
                listener.cancel()
                self.listener = nil
                queue.asyncAfter(deadline: .now() + 3) { [weak self] in self?.applyAdvertising() }
            default:
                break
            }
        }
        self.listener = listener
        listener.start(queue: queue)
    }

    /// The browser's whole list changed: phones advertising Plain's service, each by its name.
    private func found(_ results: Set<NWBrowser.Result>) {
        var byName: [String: [NWEndpoint]] = [:]
        for result in results {
            // Only a whole token counts: anything else on the service type is someone else's.
            guard case .service(let name, _, _, _) = result.endpoint, !ownNames.contains(name),
                  NearbyCard.token(fromBroadcast: name) != nil
            else { continue }
            byName[name, default: []].append(result.endpoint)
        }
        for (name, peer) in peers where byName[name] == nil {
            peer.probe?.cancel()
            peers[name] = nil
        }
        for (name, endpoints) in byName.sorted(by: { $0.key < $1.key }) {
            if peers[name] != nil {
                peers[name]?.endpoints = endpoints
            } else if peers.count < FixedChoices.nearbyPeersAtMost {
                peers[name] = Peer(endpoints: endpoints)
            }
        }
        probeDue()
    }

    private func dropPeers() {
        for peer in peers.values { peer.probe?.cancel() }
        peers.removeAll()
    }

    /// Checks the phones whose last check is old enough, the oldest first, a few at a time.
    private func probeDue() {
        guard isStarted, lastRadio == .ready else { return }
        let t = now
        var running = peers.values.count { $0.probe != nil }
        let due = peers.filter { $0.value.probe == nil && t - $0.value.lastProbe >= FixedChoices.nearbyProbeInterval }
            .sorted { $0.value.lastProbe < $1.value.lastProbe }
        for (name, _) in due {
            guard running < FixedChoices.nearbyProbesAtOnce else { break }
            probe(name)
            running += 1
        }
    }

    private func probe(_ name: String) {
        guard var peer = peers[name], let endpoint = peer.endpoints.first else { return }
        attempts += 1
        let attempt = attempts
        let connection = NWConnection(to: endpoint, using: Self.parameters)
        peer.probe = connection
        peer.lastProbe = now
        peer.attempt = attempt
        peers[name] = peer
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                finishProbe(name, attempt: attempt, answered: true)
            case .waiting, .failed:
                finishProbe(name, attempt: attempt, answered: false)
            default:
                break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + FixedChoices.nearbyProbeTimeout) { [weak self] in
            self?.finishProbe(name, attempt: attempt, answered: false)
        }
    }

    /// Ends one check: this attempt's only (a late timeout or callback from an earlier one ends nothing).
    private func finishProbe(_ name: String, attempt: Int, answered: Bool) {
        guard var peer = peers[name], peer.attempt == attempt, let connection = peer.probe else { return }
        peer.probe = nil
        if !answered, peer.endpoints.count > 1 {
            // The next check goes another way (the other interface).
            peer.endpoints.append(peer.endpoints.removeFirst())
        }
        peers[name] = peer
        connection.stateUpdateHandler = nil
        connection.cancel()
        if answered { emit(.heard(broadcast: name)) }
    }
}
