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
        var probe: (any BonjourProbing)?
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
    private let stack: BonjourStack
    private let clock: @Sendable () -> TimeInterval
    /// Every wait is multiplied by this (tests run the rules in milliseconds).
    private let timeScale: Double
    // Everything below is confined to `queue`.
    let queue = DispatchQueue(label: "dev.abrahamgonzalez.plainbrowser.nearby", qos: .userInitiated)
    private var events: (@MainActor @Sendable (NearbyTransportEvent) -> Void)?
    private var browser: (any BonjourBrowsing)?
    /// The browser said ready: Local Network is allowed, so advertising can't be refused.
    private var browserReady = false
    private var listener: (any BonjourListening)?
    /// The name the listener advertises, and whether the system said it is registered.
    private var listenerName: String?
    private var registered = false
    private var listenerAttempt = 0
    private var pathWatch: (any BonjourPathWatching)?
    private var broadcast: String?
    /// This phone's own last names, kept across sessions: the browser finds them too, and
    /// Bonjour can keep a rotated one, so they are never checked or heard.
    private var ownNames: [String] = []
    private var peers: [String: Peer] = [:]
    private var lastIngest: TimeInterval = -.infinity
    private var ingestScheduled = false
    private var attempts = 0
    private var timer: DispatchSourceTimer?
    private var lastRadio: NearbyRadio?
    private var runs = 0

    /// - Parameter defaults: where the "asked" mark lives.
    public convenience init(defaults: UserDefaults = .standard) {
        self.init(defaults: defaults, stack: .network)
    }

    /// - Parameters:
    ///   - stack: the Network.framework parts (scripted in tests).
    ///   - clock: monotonic seconds.
    init(
        defaults: UserDefaults, stack: BonjourStack,
        clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }, timeScale: Double = 1
    ) {
        self.defaults = defaults
        self.stack = stack
        self.clock = clock
        self.timeScale = timeScale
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
            guard browser == nil, timer == nil else { return }
            runs += 1
            lastRadio = nil
            startBrowser()
            let watch = stack.path()
            watch.onChange = { [weak self] subnet in self?.emit(.localNetwork(subnet.map(NearbyCard.lanKey))) }
            watch.start(queue: queue)
            pathWatch = watch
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
            browserReady = false
            stopListener()
            pathWatch?.cancel()
            pathWatch = nil
            for peer in peers.values { peer.probe?.cancel() }
            peers.removeAll()
            ingestScheduled = false
            events = nil
            broadcast = nil
            lastRadio = nil
            runs += 1
        }
    }

    // MARK: On the queue

    private var now: TimeInterval { clock() }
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

    /// Runs `work` after `delay` on the queue, unless the transport stopped (or stopped and
    /// started again) in between.
    private func later(_ delay: TimeInterval, _ work: @escaping @Sendable () -> Void) {
        let run = runs
        queue.asyncAfter(deadline: .now() + delay * timeScale) { [weak self] in
            guard let self, self.runs == run, self.isStarted else { return }
            work()
        }
    }

    private func startBrowser() {
        let browser = stack.browser()
        browser.onState = { [weak self, weak browser] state in
            guard let self, let browser, browser === self.browser else { return }
            browserChanged(state)
        }
        browser.onResultsChanged = { [weak self, weak browser] in
            guard let self, let browser, browser === self.browser else { return }
            ingestSoon()
        }
        self.browser = browser
        browser.start(queue: queue)
    }

    /// A fresh browser after `delay`: a refused or failed one never comes back by itself.
    private func restartBrowser(after delay: TimeInterval) {
        browser?.cancel()
        browser = nil
        browserReady = false
        applyAdvertising()
        later(delay) { [weak self] in
            guard let self, browser == nil else { return }
            startBrowser()
        }
    }

    private func browserChanged(_ state: BonjourPartState) {
        switch state {
        case .ready:
            browserReady = true
            report(.ready)
            // Local Network is allowed now: advertising can't be refused any more.
            applyAdvertising()
        case .waiting(denied: true), .failed(denied: true):
            // Local Network is off, or iOS's alert is still up and the system refused before the
            // person answered (TN3179). Asked again every few seconds with a fresh browser, so an
            // Allow (in the alert or in Settings) takes effect without closing the view; nothing
            // is advertised meanwhile.
            report(.unauthorized)
            restartBrowser(after: FixedChoices.nearbyDeniedRetry)
        case .waiting(denied: false):
            // Waiting for a network (Wi-Fi is off): it goes on by itself when one comes.
            browserReady = false
            applyAdvertising()
            report(.off)
        case .failed(denied: false):
            // The network changed under it: a fresh browser a moment later.
            dropPeers()
            restartBrowser(after: FixedChoices.nearbyRestartDelay)
        }
    }

    private func stopListener() {
        listener?.cancel()
        listener = nil
        listenerName = nil
        registered = false
    }

    /// Advertises the current token once the browser has shown Local Network is allowed. A
    /// listener made while iOS's alert was still up was refused and never retried by itself: the
    /// phone listed nobody and nobody listed it (the owner's test, 2026-12-07).
    private func applyAdvertising() {
        guard isStarted, browserReady, let broadcast else {
            stopListener()
            return
        }
        if listener != nil {
            guard listenerName != broadcast else { return }
            // A rotated token gets a fresh listener, so a fresh port: the old name is withdrawn
            // with the old listener, and the two are not tied by a port.
            stopListener()
        }
        guard let listener = stack.listener(broadcast) else { return report(.unsupported) }
        listenerAttempt += 1
        let attempt = listenerAttempt
        // Topped up once a second (`tick`): a flood of connections can't keep this queue busy.
        listener.connectionLimit = FixedChoices.nearbyConnectionsPerSecond
        listener.onState = { [weak self, weak listener] state in
            guard let self, let listener, listener === self.listener else { return }
            switch state {
            case .ready:
                // Registered within a few seconds, or made again.
                later(FixedChoices.nearbyRegisterTimeout) { [weak self] in
                    guard let self, listenerAttempt == attempt, !registered else { return }
                    advertiseAgain(after: 0)
                }
            case .waiting(let denied), .failed(let denied):
                advertiseAgain(after: denied ? FixedChoices.nearbyDeniedRetry : FixedChoices.nearbyRestartDelay)
            }
        }
        listener.onRegistered = { [weak self, weak listener] in
            guard let self, let listener, listener === self.listener else { return }
            registered = true
        }
        self.listener = listener
        listenerName = broadcast
        registered = false
        listener.start(queue: queue)
    }

    /// The listener is made again, under the current token.
    private func advertiseAgain(after delay: TimeInterval) {
        stopListener()
        later(delay) { [weak self] in self?.applyAdvertising() }
    }

    /// Reads the browser's list now, or a second after the last read: a list that changes all the
    /// time (fake services coming and going) is read at most once a second.
    private func ingestSoon() {
        guard !ingestScheduled else { return }
        ingestScheduled = true
        let wait = max(0, 1 - (now - lastIngest))
        later(wait) { [weak self] in
            guard let self, ingestScheduled else { return }
            ingestScheduled = false
            ingest()
        }
    }

    /// Follows the phones advertising Plain's service, each by its name: at most
    /// `nearbyPeersAtMost`, and a newcomer takes the place of one that keeps missing its checks.
    private func ingest() {
        guard isStarted, let browser else { return }
        lastIngest = now
        // Bounded: the followed phones' names and a few hundred more (each has up to a few ways in).
        let results = browser.results(limit: FixedChoices.nearbyPeersAtMost * 8)
        var listed: [String: [NWEndpoint]] = [:]
        for result in results {
            let name = result.name
            if listed[name] != nil {
                if listed[name]!.count < 4 { listed[name]!.append(result.endpoint) }
                continue
            }
            // Only a whole token counts: anything else on the service type is someone else's.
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
                // The same ways in, kept in the order the misses turned them.
                let kept = peers[name]!.endpoints.filter(endpoints.contains)
                peers[name]?.endpoints = kept + endpoints.filter { !kept.contains($0) }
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
        listener?.connectionLimit = FixedChoices.nearbyConnectionsPerSecond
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
        let connection = stack.probe(endpoint)
        peer.probe = connection
        peer.standing.probing = true
        peer.standing.lastProbe = now
        peer.attempt = attempt
        peers[name] = peer
        connection.onAnswer = { [weak self] answered in
            self?.finishProbe(name, attempt: attempt, answered: answered)
        }
        connection.start(queue: queue)
        later(FixedChoices.nearbyProbeTimeout) { [weak self] in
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
        connection.onAnswer = nil
        connection.cancel()
        if answered { emit(.heard(broadcast: name)) }
    }
}
