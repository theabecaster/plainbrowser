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
/// never a handle or an account id. No TXT record. Each token gets a fresh listener, so a fresh
/// port. Bonjour keeps a phone that walked off in its list for minutes, so a found phone counts
/// as here only while it answers a bare connection (a handshake, no data) every
/// `nearbyProbeInterval`. Everything a crowd or a flood of fake services could grow is bounded:
/// phones followed, checks at once and their time, connections taken per second, and how often
/// the browser's list is read.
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

    /// How a followed phone has answered its checks.
    struct Standing: Equatable, Sendable {
        var lastProbe: TimeInterval = -.infinity
        var lastAnswer: TimeInterval = -.infinity
        /// Checks missed in a row.
        var misses = 0
        var probing = false
    }

    private struct Peer {
        /// Where the browser found it: one per interface (Wi-Fi, peer-to-peer Wi-Fi).
        var endpoints: [NWEndpoint]
        var standing = Standing()
        var probe: NWConnection?
        var attempt = 0
    }

    /// The phones to check now, in order: first those that answered lately (so people on the
    /// list never go for want of a slot), then new ones, then those that keep missing, which are
    /// checked only every `nearbyProbeBackoff`; the oldest check first within each.
    static func due(_ standings: [String: Standing], now t: TimeInterval) -> [String] {
        func rank(_ s: Standing) -> Int {
            if t - s.lastAnswer <= FixedChoices.nearbyForget { 0 } else if s.misses < FixedChoices.nearbyProbeMisses { 1 } else { 2 }
        }
        return standings.filter { _, s in
            let every = s.misses >= FixedChoices.nearbyProbeMisses ? FixedChoices.nearbyProbeBackoff : FixedChoices.nearbyProbeInterval
            return !s.probing && t - s.lastProbe >= every
        }
        .sorted { (rank($0.value), $0.value.lastProbe, $0.key) < (rank($1.value), $1.value.lastProbe, $1.key) }
        .map(\.key)
    }

    /// Who gives up their place to a newcomer when `nearbyPeersAtMost` is full: the phone that
    /// missed the most checks in a row, never one that missed fewer than `nearbyProbeMisses`.
    static func evictee(_ standings: [String: Standing]) -> String? {
        standings.filter { $0.value.misses >= FixedChoices.nearbyProbeMisses }
            .max { ($0.value.misses, $1.key) < ($1.value.misses, $0.key) }?.key
    }

    private let defaults: UserDefaults
    // Everything below is confined to `queue`.
    private let queue = DispatchQueue(label: "dev.abrahamgonzalez.plainbrowser.nearby", qos: .userInitiated)
    private var events: (@MainActor @Sendable (NearbyTransportEvent) -> Void)?
    private var browser: NWBrowser?
    private var listener: NWListener?
    private var broadcast: String?
    /// This phone's own last names, kept across sessions: the browser finds them too, and
    /// Bonjour can keep a rotated one, so they are never checked or heard.
    private var ownNames: [String] = []
    private var peers: [String: Peer] = [:]
    /// The browser's latest list, read at most once a second.
    private var results: Set<NWBrowser.Result>?
    private var lastIngest: TimeInterval = -.infinity
    private var ingestScheduled = false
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
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
        }
    }

    public func advertise(_ broadcast: String?) {
        queue.async { [self] in
            self.broadcast = broadcast
            if let broadcast, !ownNames.contains(broadcast) {
                ownNames.append(broadcast)
                if ownNames.count > FixedChoices.nearbyOwnNamesKept { ownNames.removeFirst() }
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
            results = nil
            ingestScheduled = false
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
            self.results = results
            ingestSoon()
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
            queue.asyncAfter(deadline: .now() + FixedChoices.nearbyRestartDelay) { [weak self] in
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
            guard listener.service != service else { return }
            // A rotated token gets a fresh listener, so a fresh port: the old name is withdrawn
            // with the old listener, and the two are not tied by a port.
            listener.cancel()
            self.listener = nil
        }
        guard let listener = try? NWListener(using: Self.parameters) else { return report(.unsupported) }
        listener.service = service
        // Topped up once a second (`tick`): a flood of connections can't keep this queue busy.
        listener.newConnectionLimit = FixedChoices.nearbyConnectionsPerSecond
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
                queue.asyncAfter(deadline: .now() + FixedChoices.nearbyRestartDelay) { [weak self] in self?.applyAdvertising() }
            default:
                break
            }
        }
        self.listener = listener
        listener.start(queue: queue)
    }

    /// Reads the browser's list now, or a second after the last read: a list that changes all the
    /// time (fake services coming and going) is read at most once a second.
    private func ingestSoon() {
        guard !ingestScheduled else { return }
        ingestScheduled = true
        let wait = max(0, 1 - (now - lastIngest))
        queue.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, ingestScheduled else { return }
            ingestScheduled = false
            ingest()
        }
    }

    /// Follows the phones advertising Plain's service, each by its name: at most
    /// `nearbyPeersAtMost`, and a newcomer takes the place of one that keeps missing its checks.
    private func ingest() {
        guard isStarted, let results else { return }
        lastIngest = now
        var listed: [String: [NWEndpoint]] = [:]
        for result in results {
            // Only a whole token counts: anything else on the service type is someone else's.
            guard case .service(let name, _, _, _) = result.endpoint else { continue }
            if listed[name] != nil {
                if listed[name]!.count < 4 { listed[name]!.append(result.endpoint) }
                continue
            }
            // Followed phones always; beyond them, a bounded number of new names per read.
            guard peers[name] != nil || listed.count < FixedChoices.nearbyPeersAtMost * 2, !ownNames.contains(name),
                  NearbyCard.token(fromBroadcast: name) != nil
            else { continue }
            listed[name] = [result.endpoint]
        }
        for (name, peer) in peers where listed[name] == nil {
            peer.probe?.cancel()
            peers[name] = nil
        }
        for (name, endpoints) in listed {
            if peers[name] != nil {
                peers[name]?.endpoints = endpoints
                continue
            }
            if peers.count >= FixedChoices.nearbyPeersAtMost {
                guard let gone = Self.evictee(peers.mapValues(\.standing)) else { continue }
                peers[gone]?.probe?.cancel()
                peers[gone] = nil
            }
            peers[name] = Peer(endpoints: endpoints)
        }
        probeDue()
    }

    private func dropPeers() {
        for peer in peers.values { peer.probe?.cancel() }
        peers.removeAll()
    }

    /// Once a second: tops up the listener's connection budget and runs the checks that are due.
    private func tick() {
        listener?.newConnectionLimit = FixedChoices.nearbyConnectionsPerSecond
        probeDue()
    }

    /// Starts the checks that are due, a few at a time (`due`).
    private func probeDue() {
        guard isStarted, lastRadio == .ready else { return }
        let running = peers.values.count { $0.probe != nil }
        guard running < FixedChoices.nearbyProbesAtOnce else { return }
        for name in Self.due(peers.mapValues(\.standing), now: now).prefix(FixedChoices.nearbyProbesAtOnce - running) {
            probe(name)
        }
    }

    private func probe(_ name: String) {
        guard var peer = peers[name], let endpoint = peer.endpoints.first else { return }
        attempts += 1
        let attempt = attempts
        let connection = NWConnection(to: endpoint, using: Self.parameters)
        peer.probe = connection
        peer.standing.probing = true
        peer.standing.lastProbe = now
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
        peer.standing.probing = false
        if answered {
            peer.standing.lastAnswer = now
            peer.standing.misses = 0
        } else {
            peer.standing.misses += 1
            // The next check goes another way (the other interface).
            if peer.endpoints.count > 1 { peer.endpoints.append(peer.endpoints.removeFirst()) }
        }
        peers[name] = peer
        connection.stateUpdateHandler = nil
        connection.cancel()
        if answered { emit(.heard(broadcast: name)) }
    }
}
