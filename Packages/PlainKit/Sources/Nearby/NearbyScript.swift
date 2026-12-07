#if DEBUG
import Foundation
import MessagesCore

/// A scripted radio and server for People Nearby (Debug builds and tests): captures need people
/// around who aren't there. `-PlainPassport nearby-<scene>` uses them.
public final class ScriptedNearbyTransport: NearbyTransport, @unchecked Sendable {
    public enum Call: Equatable, Sendable { case start, advertise(String?), stop }

    private let lock = NSLock()
    private var _authorization: NearbyAuthorization
    private var _calls: [Call] = []
    private var events: (@MainActor @Sendable (NearbyTransportEvent) -> Void)?
    /// What `start` reports, a moment later, when the script runs by itself.
    public var radioOnStart: NearbyRadio?
    /// Broadcasts heard every second, when the script runs by itself (read at each beat, so a
    /// script can fill it after `start`).
    public var around: [String] {
        get { lock.withLock { _around } }
        set { lock.withLock { _around = newValue } }
    }
    private var _around: [String] = []
    /// Beats on their own (Debug captures); tests deliver events themselves.
    public var runsByItself = false
    /// Reported after `start` when the script runs by itself: on a local network or not.
    public var localNetwork: String?
    private var loop: Task<Void, Never>?

    public init(authorization: NearbyAuthorization = .allowed, radioOnStart: NearbyRadio? = nil) {
        _authorization = authorization
        self.radioOnStart = radioOnStart
    }

    public var authorization: NearbyAuthorization {
        get { lock.withLock { _authorization } }
        set { lock.withLock { _authorization = newValue } }
    }

    public var calls: [Call] { lock.withLock { _calls } }
    public var isStarted: Bool { lock.withLock { events != nil } }

    public func start(_ events: @escaping @MainActor @Sendable (NearbyTransportEvent) -> Void) {
        lock.withLock {
            _calls.append(.start)
            self.events = events
            if _authorization == .notDetermined { _authorization = .allowed }
        }
        guard runsByItself else { return }
        let radio = radioOnStart, local = localNetwork
        loop = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            if let radio { self?.emit(.radio(radio)) }
            if let local { self?.emit(.localNetwork(local)) }
            while !Task.isCancelled, let self {
                for broadcast in self.around { self.emit(.heard(broadcast: broadcast)) }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    public func advertise(_ broadcast: String?) { lock.withLock { _calls.append(.advertise(broadcast)) } }

    public func stop() {
        loop?.cancel()
        lock.withLock {
            _calls.append(.stop)
            events = nil
        }
    }

    /// Delivers an event as the radio would.
    @MainActor public func emit(_ event: NearbyTransportEvent) {
        let events = lock.withLock { self.events }
        events?(event)
    }
}

/// A server that knows the scripted people's tokens.
public actor ScriptedNearbyDirectory: NearbyDirectory {
    public struct Person: Sendable {
        public var token: Data
        public var accountID: String
        public var contents: NearbyCard.Contents
    }

    public private(set) var people: [Person] = []
    public private(set) var published: [Data] = []
    /// Every publish asked for, failed ones too.
    public private(set) var publishAttempts = 0
    public private(set) var resolved: [[Data]] = []
    public private(set) var ended: [Data] = []
    public var publishFailure: NearbyFailure?
    public var resolveFailure: NearbyFailure?
    public var aroundFailure: NearbyFailure?
    /// Accounts the server sees behind the caller's network address (`around`).
    public private(set) var sameNetwork: Set<String> = []
    public private(set) var aroundAsked: [Data] = []
    public private(set) var aroundLans: [String] = []
    public private(set) var meetCodes: [String] = []
    /// Accounts the server leaves out (a block).
    public var hidden: Set<String> = []
    /// Answers with another handle than the card's, as a lying server would.
    public var swapsHandles = false

    public init() {}

    /// A scripted person: the broadcast a phone near them hears.
    @discardableResult
    public func add(name: String, handle: String, accountID: String = UUID().uuidString.lowercased()) -> String {
        let token = NearbyCard.makeToken()
        people.append(Person(token: token, accountID: accountID, contents: NearbyCard.Contents(name: name, handle: handle, k: nil)))
        return NearbyCard.broadcast(token)
    }

    public func setPublishFailure(_ failure: NearbyFailure?) { publishFailure = failure }
    public func setAroundFailure(_ failure: NearbyFailure?) { aroundFailure = failure }
    /// The scripted person with this account is (or is no longer) on the caller's network.
    public func setSameNetwork(_ accountID: String, _ on: Bool) {
        if on { sameNetwork.insert(accountID) } else { sameNetwork.remove(accountID) }
    }
    public func setResolveFailure(_ failure: NearbyFailure?) { resolveFailure = failure }
    public func hide(_ accountID: String) { hidden.insert(accountID) }
    public func setSwapsHandles(_ on: Bool) { swapsHandles = on }

    public func publish(id: Data, card: Data) async throws(NearbyFailure) {
        publishAttempts += 1
        if let publishFailure { throw publishFailure }
        published.append(id)
    }

    public func resolve(_ ids: [Data]) async throws(NearbyFailure) -> [NearbyEntry] {
        resolved.append(ids)
        if let resolveFailure { throw resolveFailure }
        return people.compactMap { person in
            let id = NearbyCard.id(person.token)
            guard ids.contains(id), !hidden.contains(person.accountID),
                  let card = try? NearbyCard.seal(person.contents, token: person.token)
            else { return nil }
            return NearbyEntry(id: id, accountID: person.accountID, handle: swapsHandles ? "mallory" : person.contents.handle, card: card)
        }
    }

    public func around(id: Data, lan: String) async throws(NearbyFailure) -> [NearbyEntry] {
        aroundAsked.append(id)
        aroundLans.append(lan)
        if let aroundFailure { throw aroundFailure }
        return people.compactMap { person in
            guard sameNetwork.contains(person.accountID), !hidden.contains(person.accountID),
                  let card = try? NearbyCard.seal(person.contents, token: person.token)
            else { return nil }
            return NearbyEntry(id: NearbyCard.id(person.token), accountID: person.accountID, handle: person.contents.handle, card: card)
        }
    }

    public func allowMeetCode(_ code: String) async { meetCodes.append(code) }

    public func end(id: Data) async { ended.append(id) }
}
#endif
