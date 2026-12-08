import BrowserCore
import Foundation
import MessagesCore
import Observation
import PerfSignposts

/// People Nearby while the Passport's drop-down is open (docs/research/nearby.md): this phone
/// publishes a fresh token and advertises it, hears the tokens of phones around it that have
/// the view open too, asks the server who they are, and opens their cards. Closing stops the
/// radio and ends the token at once.
///
/// Nothing runs unless `open()` was called and `close()` was not: no browsing, no advertisement,
/// no request.
@MainActor
@Observable
public final class NearbySession {
    public enum Phase: Equatable, Sendable {
        /// Closed: nothing runs.
        case idle
        /// iOS has never asked: the explanation shows with Continue, and nothing runs yet.
        case explaining
        /// Publishing and turning the radio on.
        case starting
        case looking
        /// Wi-Fi is off: no phone can be found.
        case wifiOff
        /// Local Network is off for Plain in Settings.
        case denied
        case unsupported
        /// The server could not be reached or refused: a line and Try Again.
        case failed(Failure)
    }

    public enum Failure: Equatable, Sendable { case offline, busy, other }

    /// How a person was found. Both can hold at once.
    public struct Via: OptionSet, Equatable, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        /// Their phone answered over Wi-Fi (Bonjour): their own card, with their name.
        public static let radio = Via(rawValue: 1)
        /// The server saw them on the view behind this phone's network address: the handle only
        /// (their card opens only with the token their phone broadcasts).
        public static let network = Via(rawValue: 2)
    }

    /// Someone on the view near this phone: named by the server, with their own card's name when
    /// their phone was heard.
    public struct Person: Identifiable, Equatable, Sendable {
        public var id: String { accountID }
        public var accountID: String
        public var handle: String
        /// Their profile's name, from their card; empty when they have none or were matched by
        /// network only.
        public var name: String
        /// Their key's fingerprint, from their own phone: an Add checks the server's key against it.
        public var k: String?
        public var via: Via
        /// What an Add on them carries (`met`'s `n`), so their phone shows the add live
        /// (`NearbyCard.meetCode`). From their latest published id.
        public var meetCode: String
        public var firstHeard: TimeInterval
        /// Last heard over Wi-Fi, or last named by network.
        public var lastHeard: TimeInterval
        var heardAt: TimeInterval = -.infinity
        var matchedAt: TimeInterval = -.infinity

        public init(accountID: String, handle: String, name: String, k: String?, via: Via, meetCode: String, firstHeard: TimeInterval, lastHeard: TimeInterval) {
            self.accountID = accountID
            self.handle = handle
            self.name = name
            self.k = k
            self.via = via
            self.meetCode = meetCode
            self.firstHeard = firstHeard
            self.lastHeard = lastHeard
        }
    }

    /// Who this phone is, for its card: nil until the account has a handle.
    public struct Me: Equatable, Sendable {
        public var name: String
        public var handle: String
        public var k: String?
        public init(name: String, handle: String, k: String?) {
            self.name = name
            self.handle = handle
            self.k = k
        }
    }

    public private(set) var phase = Phase.idle {
        didSet { if (phase == .idle) != (oldValue == .idle) { mirror() } }
    }
    /// In the order they were first heard, so rows never jump.
    public private(set) var people: [Person] = [] {
        didSet { if people.map(\.accountID) != oldValue.map(\.accountID) { mirror() } }
    }
    /// Looking for `nearbyQuietAfter` with nobody found: say so, with what to try. Never a
    /// "Looking…" that runs forever.
    public private(set) var isQuiet = false
    /// This phone is on a local network (Wi-Fi or wired): the server also matches people behind
    /// the same address, which needs no Local Network permission.
    public private(set) var onLocalNetwork = false
    /// The local network's key (`NearbyCard.lanKey`), for the server's match.
    @ObservationIgnored private var lan: String?

    @ObservationIgnored let transport: any NearbyTransport
    @ObservationIgnored let directory: any NearbyDirectory
    @ObservationIgnored let me: @MainActor () -> Me?
    @ObservationIgnored let now: @MainActor () -> TimeInterval
    @ObservationIgnored private let runsTimer: Bool
    /// The conversations' mirror of who is near (`NearbyPresence`): told each time the list or
    /// whether it runs changes.
    @ObservationIgnored private let presence: NearbyPresence?

    // Session state, reset by `close()`.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var token: Data?
    @ObservationIgnored private var tokenSince: TimeInterval = 0
    /// Why the last publish failed, for the line when the token runs out with no fresh one.
    @ObservationIgnored private var lastFailure: NearbyFailure?
    @ObservationIgnored private var publishing = false
    @ObservationIgnored private var radio: NearbyRadio?
    /// Heard tokens: when, and the person they named and when the server said so (nil: not
    /// asked yet, or nobody). A naming is trusted only for `nearbyNamingLife`: a token replayed
    /// from a recording is asked about again, and the server's answer decides.
    @ObservationIgnored private var heard: [Data: (at: TimeInterval, account: String?, namedAt: TimeInterval)] = [:]
    @ObservationIgnored private var asked: [Data: TimeInterval] = [:]
    @ObservationIgnored private var resolving = false
    @ObservationIgnored private var lastResolve: TimeInterval = -.infinity
    @ObservationIgnored private var holdUntil: TimeInterval = 0
    @ObservationIgnored private var lastPublish: TimeInterval = -.infinity
    @ObservationIgnored private var timer: Task<Void, Never>?
    /// When the view started looking, or when the list last went empty: the quiet clock.
    @ObservationIgnored private var emptySince: TimeInterval?
    @ObservationIgnored private var openedAt: TimeInterval = 0
    @ObservationIgnored private var aroundInFlight = false
    @ObservationIgnored private var lastAround: TimeInterval = -.infinity
    /// False once this server answered that it has no `around` (an older server): not asked again
    /// this session.
    @ObservationIgnored private var aroundSupported = true

    /// - Parameters:
    ///   - me: this account's card contents, read at each publish.
    ///   - now: monotonic seconds (tests drive their own).
    ///   - runsTimer: false in tests, which call `tick()` themselves.
    ///   - presence: the conversations' mirror (`NearbyPresence.shared` in the app).
    public init(
        transport: any NearbyTransport, directory: any NearbyDirectory, me: @escaping @MainActor () -> Me?,
        now: (@MainActor () -> TimeInterval)? = nil, runsTimer: Bool = true, presence: NearbyPresence? = nil
    ) {
        self.presence = presence
        self.transport = transport
        self.directory = directory
        self.me = me
        self.now = now ?? { ProcessInfo.processInfo.systemUptime }
        self.runsTimer = runsTimer
    }

    isolated deinit {
        timer?.cancel()
        // Gone without a close: nothing it found stays shown.
        presence?.update([], isOpen: false)
    }

    private func mirror() {
        presence?.update(Set(people.map(\.accountID)), isOpen: phase != .idle)
    }

    public var isOpen: Bool { phase != .idle }

    // MARK: Open and close

    /// The drop-down opened (or the app came back with it open).
    public func open() {
        guard phase == .idle else { return }
        Signposts.signposter.emitEvent(Signposts.nearbyToggle, "open")
        switch transport.authorization {
        case .notDetermined: phase = .explaining
        case .denied: phase = .denied
        case .allowed: begin()
        }
    }

    /// Continue under the explanation: iOS asks now.
    public func allow() {
        guard phase == .explaining else { return }
        Signposts.signposter.emitEvent(Signposts.nearbyToggle, "allow")
        begin()
    }

    /// Try Again after a failure.
    public func retry() {
        guard case .failed = phase else { return }
        holdUntil = 0
        phase = .starting
        rotateSoon()
    }

    /// The drop-down closed, the Passport went, or the app left the front: everything stops.
    public func close() {
        guard phase != .idle else { return }
        Signposts.signposter.emitEvent(Signposts.nearbyToggle, "close")
        let ending = token.map(NearbyCard.id)
        generation += 1
        timer?.cancel()
        timer = nil
        transport.stop()
        if let ending { end(ending) }
        token = nil
        lastFailure = nil
        publishing = false
        radio = nil
        heard = [:]
        asked = [:]
        resolving = false
        lastResolve = -.infinity
        holdUntil = 0
        lastPublish = -.infinity
        people = []
        isQuiet = false
        onLocalNetwork = false
        lan = nil
        emptySince = nil
        aroundInFlight = false
        lastAround = -.infinity
        aroundSupported = true
        phase = .idle
    }

    private func begin() {
        phase = .starting
        openedAt = now()
        emptySince = openedAt
        let mine = generation
        transport.start { [weak self] event in
            guard let self, self.generation == mine else { return }
            self.handle(event)
        }
        if runsTimer {
            timer = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard let self, self.generation == mine else { return }
                    self.tick()
                }
            }
        }
        rotateSoon()
    }

    /// Ends one published id at the server, off the main actor. Only that id: an earlier
    /// session's end never ends a newer one.
    private func end(_ id: Data) {
        let directory = directory
        Task.detached { await directory.end(id: id) }
    }

    // MARK: The token

    /// Schedules a rotation for this session only: a close before it runs cancels it.
    private func rotateSoon() {
        let mine = generation
        Task { await rotate(generation: mine) }
    }

    /// A fresh token: sealed and published first, advertised only once the server holds its id,
    /// so nobody can take the id after hearing it.
    func rotate(generation mine: Int) async {
        guard generation == mine, !publishing else { return }
        guard let me = me() else {
            phase = .failed(.other)
            return
        }
        publishing = true
        lastPublish = now()
        let interval = Signposts.signposter.beginInterval(Signposts.nearbyPublish)
        var outcome: Result<Data, NearbyFailure> = .failure(.taken)
        // A taken id (vanishingly rare) gets one more fresh token.
        for _ in 0..<2 {
            let contents = NearbyCard.Contents(name: me.name, handle: me.handle, k: me.k)
            let sealed: (token: Data, id: Data, card: Data)? = await Task.detached(priority: .userInitiated) {
                let token = NearbyCard.makeToken()
                guard let card = try? NearbyCard.seal(contents, token: token) else { return nil }
                return (token, NearbyCard.id(token), card)
            }.value
            guard let sealed else { outcome = .failure(.server); break }
            guard generation == mine else { break }
            do {
                try await directory.publish(id: sealed.id, card: sealed.card)
                // Closed while it was on its way: this id was never advertised; it ends now.
                guard generation == mine else { end(sealed.id); return }
                outcome = .success(sealed.token)
                break
            } catch .taken {
                outcome = .failure(.taken)
            } catch {
                outcome = .failure(error)
                break
            }
        }
        Signposts.signposter.endInterval(Signposts.nearbyPublish, interval)
        guard generation == mine else { return }
        publishing = false
        switch outcome {
        case .success(let fresh):
            token = fresh
            tokenSince = now()
            lastFailure = nil
            transport.advertise(NearbyCard.broadcast(fresh))
            // An Add from someone who found this phone carries this code: it shows here live.
            let directory = directory, code = NearbyCard.meetCode(NearbyCard.id(fresh))
            Task.detached { await directory.allowMeetCode(code) }
            if phase == .starting || isFailed { phase = phaseForRadio }
        case .failure(let failure):
            // A phone already looking keeps its list and its token until the token's hard end
            // (`tick`); the publish is tried again after `nearbyRetryInterval`.
            lastFailure = failure
            if token == nil { phase = .failed(Self.failure(failure)) }
            if case .rateLimited(let seconds) = failure { holdUntil = now() + TimeInterval(seconds) }
        }
    }

    private static func failure(_ failure: NearbyFailure) -> Failure {
        switch failure {
        case .offline: .offline
        case .rateLimited: .busy
        default: .other
        }
    }

    private var isFailed: Bool { if case .failed = phase { true } else { false } }

    private var phaseForRadio: Phase {
        switch radio {
        case .ready?: .looking
        case .off?: .wifiOff
        case .unauthorized?: .denied
        case .unsupported?: .unsupported
        case nil: token == nil ? .starting : .looking
        }
    }

    // MARK: The radio

    func handle(_ event: NearbyTransportEvent) {
        switch event {
        case .radio(let state):
            radio = state
            if state != .ready {
                // Everyone heard over the radio is asked about again when it is back; people the
                // server matches by network stay.
                heard = [:]
                asked = [:]
                dropRadio()
            }
            if !isFailed || state != .ready { phase = phaseForRadio }
        case .heard(let broadcast):
            guard let heardToken = NearbyCard.token(fromBroadcast: broadcast), heardToken != token else { return }
            let t = now()
            var account = heard[heardToken]?.account
            let namedAt = heard[heardToken]?.namedAt ?? 0
            if account != nil, t - namedAt > FixedChoices.nearbyNamingLife { account = nil }
            heard[heardToken] = (t, account, namedAt)
            if let account, let index = people.firstIndex(where: { $0.accountID == account }) {
                people[index].heardAt = t
                people[index].lastHeard = max(people[index].lastHeard, t)
            }
            if account == nil { resolveSoon() }
        case .localNetwork(let key):
            // Another network (or none): whoever the server matched on the last one goes.
            if key != lan { dropNetwork() }
            lan = key
            onLocalNetwork = key != nil
        }
    }

    /// People known only by radio leave; the rest stay, by network only.
    private func dropRadio() {
        people = people.compactMap { person in
            var person = person
            person.via.remove(.radio)
            person.heardAt = -.infinity
            return person.via.isEmpty ? nil : person
        }
        noteCount()
    }

    private func dropNetwork() {
        people = people.compactMap { person in
            var person = person
            person.via.remove(.network)
            person.matchedAt = -.infinity
            return person.via.isEmpty ? nil : person
        }
        noteCount()
    }

    /// The quiet clock: it runs while the list is empty.
    private func noteCount() {
        if people.isEmpty {
            if emptySince == nil { emptySince = now() }
        } else {
            emptySince = nil
            isQuiet = false
        }
    }

    // MARK: The clock

    /// Once a second while open: forget who went, rotate the token, ask about what was heard.
    public func tick() {
        guard phase != .idle, phase != .explaining else { return }
        let t = now()
        // Forget people and tokens not heard for a while: over the radio after `nearbyForget`,
        // by network once the server stops naming them.
        people = people.compactMap { person in
            var person = person
            if person.via.contains(.radio), t - person.heardAt > FixedChoices.nearbyForget { person.via.remove(.radio) }
            if person.via.contains(.network), t - person.matchedAt > FixedChoices.nearbyAroundForget { person.via.remove(.network) }
            return person.via.isEmpty ? nil : person
        }
        noteCount()
        heard = heard.filter { t - $0.value.at <= FixedChoices.nearbyForget }
        asked = asked.filter { t - $0.value < FixedChoices.nearbyUnknownRetry }
        // A token is never advertised past its hard end, even when no fresh one could be
        // published: an offline phone stops broadcasting instead of becoming trackable.
        if let current = token, t - tokenSince >= FixedChoices.nearbyAdvertiseMax {
            transport.advertise(nil)
            end(NearbyCard.id(current))
            token = nil
            people = []
            noteCount()
            phase = .failed(Self.failure(lastFailure ?? .offline))
        }
        // Rotate when due; after a failure that can pass (offline, busy), try again by itself
        // every few seconds once the server's wait is over. Try Again does it at once.
        if !publishing, t >= holdUntil, t - lastPublish >= FixedChoices.nearbyRetryInterval {
            if token != nil, t - tokenSince >= FixedChoices.nearbyTokenRotation {
                rotateSoon()
            } else if token == nil, isFailedRetryable {
                rotateSoon()
            }
        }
        // Nobody for a while, while looking (or while the radio is refused but the network
        // still matches): say so.
        let searching = token != nil && [.looking, .denied].contains(phase)
        isQuiet = searching && people.isEmpty && emptySince.map { t - $0 >= FixedChoices.nearbyQuietAfter } == true
        resolveSoon()
        aroundSoon()
    }

    private var isFailedRetryable: Bool {
        if case .failed(let failure) = phase { failure != .other } else { false }
    }

    // MARK: Asking the server

    private func resolveSoon() {
        guard !resolving, token != nil, now() - lastResolve >= FixedChoices.nearbyResolveInterval, now() >= holdUntil else { return }
        let t = now()
        let wanted = heard.filter { $0.value.account == nil && asked[$0.key] == nil }.sorted { $0.value.at > $1.value.at }
            .prefix(FixedChoices.nearbyResolveBatch).map(\.key)
        guard !wanted.isEmpty else { return }
        resolving = true
        lastResolve = t
        for token in wanted { asked[token] = t }
        let mine = generation
        Task { await resolve(Array(wanted), generation: mine) }
    }

    private func resolve(_ tokens: [Data], generation mine: Int) async {
        let interval = Signposts.signposter.beginInterval(Signposts.nearbyResolve)
        defer { Signposts.signposter.endInterval(Signposts.nearbyResolve, interval) }
        let byID = Dictionary(uniqueKeysWithValues: tokens.map { (NearbyCard.id($0), $0) })
        let answer: Result<[NearbyEntry], NearbyFailure>
        do {
            answer = .success(try await directory.resolve(Array(byID.keys)))
        } catch {
            answer = .failure(error)
        }
        guard generation == mine else { return }
        resolving = false
        switch answer {
        case .failure(.notOnView):
            // This phone's own token lapsed (the app was held up): publish again, then ask again.
            for token in tokens { asked[token] = nil }
            await rotate(generation: mine)
        case .failure(.rateLimited(let seconds)):
            holdUntil = now() + TimeInterval(seconds)
            for token in tokens { asked[token] = nil }
        case .failure:
            for token in tokens { asked[token] = nil }
            lastResolve = now() + 4
        case .success(let entries):
            let opened: [(token: Data, entry: NearbyEntry, card: NearbyCard.Contents)] = await Task.detached(priority: .userInitiated) {
                entries.compactMap { entry in
                    guard let token = byID[entry.id], let card = NearbyCard.open(entry.card, token: token),
                          card.handle == entry.handle.lowercased(), Self.isHandle(card.handle)
                    else { return nil }
                    return (token, entry, card)
                }
            }.value
            guard generation == mine else { return }
            let t = now()
            for (token, entry, card) in opened {
                guard let seen = heard[token] else { continue }
                heard[token] = (seen.at, entry.accountID, t)
                let code = NearbyCard.meetCode(entry.id)
                if let index = people.firstIndex(where: { $0.accountID == entry.accountID }) {
                    people[index].name = card.name
                    people[index].k = card.k
                    people[index].via.insert(.radio)
                    people[index].meetCode = code
                    people[index].heardAt = max(people[index].heardAt, seen.at)
                    people[index].lastHeard = max(people[index].lastHeard, seen.at)
                } else {
                    var person = Person(
                        accountID: entry.accountID, handle: card.handle, name: card.name, k: card.k, via: .radio, meetCode: code,
                        firstHeard: t, lastHeard: seen.at
                    )
                    person.heardAt = seen.at
                    people.append(person)
                }
            }
            noteCount()
        }
    }

    // MARK: Matched by network

    /// On a local network, asks the server who else is on the view behind this phone's address:
    /// quickly while the view is new, then slower.
    private func aroundSoon() {
        guard let lan, aroundSupported, !aroundInFlight, let token, now() >= holdUntil else { return }
        let t = now()
        let every = t - openedAt < FixedChoices.nearbyAroundFastFor ? FixedChoices.nearbyAroundInterval : FixedChoices.nearbyAroundSlowInterval
        guard t - lastAround >= every else { return }
        aroundInFlight = true
        lastAround = t
        let mine = generation, id = NearbyCard.id(token)
        Task { await around(id: id, lan: lan, generation: mine) }
    }

    private func around(id: Data, lan: String, generation mine: Int) async {
        let answer: Result<[NearbyEntry], NearbyFailure>
        do {
            answer = .success(try await directory.around(id: id, lan: lan))
        } catch {
            answer = .failure(error)
        }
        guard generation == mine else { return }
        aroundInFlight = false
        switch answer {
        case .failure(.unsupported):
            aroundSupported = false
        case .failure(.notOnView):
            // This phone's own token lapsed: the next rotation publishes again.
            if !publishing { await rotate(generation: mine) }
        case .failure(.rateLimited(let seconds)):
            holdUntil = now() + TimeInterval(seconds)
        case .failure:
            lastAround = now() + 4
        case .success(let entries):
            guard self.lan == lan else { return }
            let t = now()
            for entry in entries {
                let handle = entry.handle.lowercased()
                guard Self.isHandle(handle) else { continue }
                let code = NearbyCard.meetCode(entry.id)
                if let index = people.firstIndex(where: { $0.accountID == entry.accountID }) {
                    people[index].via.insert(.network)
                    people[index].matchedAt = t
                    people[index].lastHeard = max(people[index].lastHeard, t)
                    // Heard over the radio: its own card's code stays (the same id).
                    if !people[index].via.contains(.radio) { people[index].meetCode = code }
                } else {
                    var person = Person(accountID: entry.accountID, handle: handle, name: "", k: nil, via: .network, meetCode: code, firstHeard: t, lastHeard: t)
                    person.matchedAt = t
                    people.append(person)
                }
            }
            noteCount()
        }
    }

    nonisolated static func isHandle(_ handle: String) -> Bool {
        !handle.isEmpty && handle.utf8.count <= 32
            && handle.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "." || $0 == "_") }
    }
}
