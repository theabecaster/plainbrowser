#if os(iOS)
import BrowserCore
import DesignSystem
import Foundation
import Messages
import Nearby
import Observation
import PerfSignposts
import UIKit

/// Add Friends (docs/research/add-friends-redesign.md): one screen for every way to add someone.
/// A typed username's row, friend requests with Accept in place, people nearby live, and the
/// people this account asked. Every action answers in the row it was taken from: Add turns into
/// "Requested" with Message, Accept into "Friends" with Message, and the rows stay until the
/// screen closes.
@MainActor
@Observable
public final class AddFriendsModel {
    /// Where the typed username stands.
    public enum Search: Equatable, Sendable {
        case empty
        /// Typed, not looked up yet (too short, or the automatic lookups are spent): Return looks up.
        case typed(String)
        /// Return on a name that can't be a username: the rule it breaks.
        case invalid(HandleProblem)
        case checking(String)
        case found(String, PassportCheck)
        /// The user's own username.
        case own(String)
        case notFound(String)
        /// A line, with Try Again where trying again can help.
        case failed(String, line: String, canRetry: Bool)

        /// The username this state is about, when it is about one.
        public var handle: String? {
            switch self {
            case .empty, .invalid: nil
            case .typed(let handle), .checking(let handle), .found(let handle, _), .own(let handle), .notFound(let handle),
                 .failed(let handle, _, _): handle
            }
        }
    }

    /// Where the user stands with one person, for the button on their row.
    public enum Relation: Equatable, Sendable {
        /// Add.
        case none
        case adding
        /// Asked; they have not answered. Message opens the conversation.
        case requested(conversationID: String?)
        /// They asked: Accept.
        case wantsYou(FriendRequest)
        /// Friends (or just accepted): Message.
        case friends(conversationID: String?)
        case blocked
        /// The row's line; the button tries again.
        case failed(String)

        /// The conversation with them, where one is known: a report reads it.
        public var conversationID: String? {
            switch self {
            case .requested(let id), .friends(let id): id
            case .wantsYou(let request): request.id
            case .none, .adding, .blocked, .failed: nil
            }
        }
    }

    /// One Add's progress, per account (lowercased id).
    enum AddStep: Equatable {
        case adding
        case requested(conversationID: String)
        case failed(String)
    }

    public private(set) var query = ""
    public private(set) var search = Search.empty
    /// "Checking…" in the row, once the wait is noticeable.
    public private(set) var isSlow = false
    /// Accounts whose Add has waited long enough to show a spinner.
    public private(set) var slowAdds: Set<String> = []
    /// Accounts whose chat is being made (`openChat`), and those where that failed.
    @ObservationIgnored private var openingChats: Set<String> = []
    @ObservationIgnored private var failedChats: Set<String> = []
    private(set) var steps: [String: AddStep] = [:]
    /// Requests answered here, by conversation, kept so their rows stay ("Friends" or "Joined",
    /// Message or Open) until the screen closes.
    private(set) var accepted: [String: FriendRequest] = [:]
    public var showsAllRequests = false
    /// People Nearby is on: it runs whenever Add Friends is on top. Kept across launches.
    public private(set) var nearbyOn: Bool

    @ObservationIgnored let service: any PassportService
    @ObservationIgnored let home: PassportHomeModel
    /// People Nearby (nearby-v2's API, docs/research/nearby.md "The API"); nil where the app can't
    /// look for people nearby.
    @ObservationIgnored let nearby: PassportNearby?
    /// Whether this screen has told People Nearby it shows it (`setShown` counts).
    @ObservationIgnored private var showsNearby = false
    @ObservationIgnored let isOnline: @Sendable () -> Bool
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var cache: [String: Search] = [:]
    @ObservationIgnored private var autoLookups = 0
    @ObservationIgnored private var lookupTask: Task<Void, Never>?
    @ObservationIgnored private var slowTask: Task<Void, Never>?
    @ObservationIgnored private var isShown = false
    @ObservationIgnored private var isActive = true
    /// What covers Add Friends now (a person card, the scanner, the share sheet).
    @ObservationIgnored private var covers: Set<String> = []

    /// Waits for tests: the pause before a lookup and the spinner's delay.
    @ObservationIgnored var lookupPause: Duration = .seconds(FixedChoices.addFriendsLookupPause)
    @ObservationIgnored var spinnerDelay: Duration = .seconds(FixedChoices.addFriendsSpinnerDelay)

    static let nearbyOffKey = "plain.addFriends.nearbyOff"

    public init(
        service: any PassportService, home: PassportHomeModel, nearby: PassportNearby?, defaults: UserDefaults = TestIsolation.defaults,
        isOnline: (@Sendable () -> Bool)? = nil
    ) {
        self.service = service
        self.home = home
        self.nearby = nearby
        self.defaults = defaults
        self.isOnline = isOnline ?? { PassportReachability.shared.isOnline }
        nearbyOn = !defaults.bool(forKey: Self.nearbyOffKey)
    }

    isolated deinit {
        lookupTask?.cancel()
        slowTask?.cancel()
        // A counted `setShown(true)` never outlives this screen.
        if showsNearby { nearby?.setShown(false) }
    }

    // MARK: Search

    /// The field changed. The shown result goes at once (no stale Add); a valid username is looked
    /// up after a pause, at most `addFriendsAutoLookups` times per screen, or at once from the cache.
    public func setQuery(_ typed: String) {
        let handle = String(HandleRules.normalize(typed).prefix(FixedChoices.handleLength.upperBound))
        guard handle != query else { return }
        query = handle
        lookupTask?.cancel()
        slowTask?.cancel()
        isSlow = false
        guard !handle.isEmpty else { return search = .empty }
        if let known = cache[handle] { return search = known }
        search = .typed(handle)
        let problem = HandleRules.problem(handle)
        guard problem == nil || problem == .digitsOnly, handle.count >= FixedChoices.addFriendsLookupMinLength,
              autoLookups < FixedChoices.addFriendsAutoLookups else { return }
        let pause = lookupPause
        lookupTask = Task { [weak self] in
            try? await Task.sleep(for: pause)
            guard !Task.isCancelled, let self, self.query == handle else { return }
            self.autoLookups += 1
            await self.lookUp(handle, how: "auto")
        }
    }

    /// Return: look up now, or say which rule the name breaks.
    public func submit() {
        switch HandleRules.searchReturn(query) {
        case .nothing: return
        case .explain(let problem):
            search = .invalid(problem)
            Haptic.nothingThere.play()
        case .search(let handle):
            lookupTask?.cancel()
            if let known = cache[handle], case .found = known { return search = known }
            lookupTask = Task { [weak self] in await self?.lookUp(handle, how: "return") }
        }
    }

    /// Try Again on a failed lookup.
    public func retry() {
        guard let handle = search.handle else { return }
        cache[handle] = nil
        lookupTask?.cancel()
        lookupTask = Task { [weak self] in await self?.lookUp(handle, how: "retry") }
    }

    private func lookUp(_ handle: String, how: StaticString) async {
        if handle == service.account.account?.handle {
            search = .own(handle)
            cache[handle] = search
            return
        }
        search = .checking(handle)
        isSlow = false
        slowTask?.cancel()
        let delay = spinnerDelay
        slowTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, self.search == .checking(handle) else { return }
            self.isSlow = true
        }
        let interval = Signposts.signposter.beginInterval(Signposts.addFriendsLookup, "\(how)")
        let service = service
        let next: Search
        do {
            let check = try await withPassportTimeout(FixedChoices.scanCheckTimeout) {
                try await service.check(PassportCode(handle: handle), scanned: false)
            }
            next = .found(handle, check)
        } catch {
            next = Self.failure(PassportFailure(error, isOnline: isOnline()), handle: handle)
        }
        Signposts.signposter.endInterval(Signposts.addFriendsLookup, interval)
        slowTask?.cancel()
        // Only for the text in the field now.
        guard query == handle, !Task.isCancelled else { return }
        isSlow = false
        search = next
        switch next {
        case .found, .notFound: cache[handle] = next
        default: break
        }
    }

    static func failure(_ failure: PassportFailure, handle: String) -> Search {
        switch failure {
        case .notFound: .notFound(handle)
        case .offline: .failed(handle, line: MessagesWording.offline, canRetry: true)
        case .unreachable: .failed(handle, line: MessagesWording.unreachable, canRetry: true)
        case .rateLimited(let seconds): .failed(handle, line: MessagesLimit.lookups.message(retryAfter: seconds), canRetry: false)
        default: .failed(handle, line: AddFriendsWording.couldntLookUp(handle), canRetry: true)
        }
    }

    // MARK: Where the user stands with someone

    public func relation(of friend: Friend, state: PersonCheck.State? = nil) -> Relation {
        let account = friend.id.lowercased()
        switch steps[account] {
        case .adding?: return .adding
        case .failed(let line)?: return .failed(line)
        default: break
        }
        // Only a DM makes friends; joining a group does not.
        if let request = accepted.values.first(where: { !$0.isGroup && $0.from.id.lowercased() == account }) {
            return .friends(conversationID: request.id)
        }
        if friend.isBlocked || state == .blocked { return .blocked }
        if let request = service.requests.first(where: { $0.direction == .incoming && !$0.isGroup && $0.from.id.lowercased() == account }) {
            return .wantsYou(request)
        }
        if case .requested(let conversation)? = steps[account] { return .requested(conversationID: conversation) }
        if let request = service.requests.first(where: { $0.direction == .outgoing && $0.from.id.lowercased() == account }) {
            return .requested(conversationID: request.id)
        }
        if let known = service.friends.first(where: { $0.id.lowercased() == account }) {
            return .friends(conversationID: known.conversationID)
        }
        switch state {
        case .contact?, .devicesChanged?, .identityChanged?: return .friends(conversationID: friend.conversationID)
        default: return .none
        }
    }

    // MARK: Add

    /// Add on a checked person: the request goes, and the row says Requested. A person who already
    /// asked is accepted instead; a friend's Message opens the conversation (the view does that).
    public func add(_ check: PassportCheck, from source: StaticString = "search") async {
        let account = check.friend.id.lowercased()
        if case .wantsYou(let request) = relation(of: check.friend, state: check.state) {
            _ = await accept(request)
            return
        }
        guard steps[account] != .adding else { return }
        steps[account] = .adding
        let interval = Signposts.signposter.beginInterval(Signposts.addFriendsAdd, "\(source)")
        let started = ContinuousClock.now
        let delay = spinnerDelay
        let spinner = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, self.steps[account] == .adding else { return }
            self.slowAdds.insert(account)
        }
        do {
            // The engine keeps one check at a time, and any screen's check (the scanner, People
            // Nearby, another lookup) replaces it: an Add checks again right before it acts.
            let service = service
            let code = PassportCode(handle: check.friend.handle)
            let fresh = try await withPassportTimeout(FixedChoices.scanCheckTimeout) { try await service.check(code, scanned: false) }
            guard fresh.friend.id.lowercased() == account, fresh.state == .new || fresh.state == .contact else {
                throw PassportFailure.notAllowed
            }
            let conversation = try await service.add(fresh, n: nil)
            steps[account] = .requested(conversationID: conversation)
            if ContinuousClock.now - started > .milliseconds(120) { Haptic.success.play() }
            announceToVoiceOver(AddFriendsWording.requested)
        } catch {
            steps[account] = .failed(Self.addLine(PassportFailure(error, isOnline: isOnline()), handle: check.friend.handle))
            Haptic.failed.play()
        }
        spinner.cancel()
        slowAdds.remove(account)
        Signposts.signposter.endInterval(Signposts.addFriendsAdd, interval)
    }

    /// Message on a person without a chat here yet: makes it. Nil when it failed, and the row says so;
    /// its Try Again comes back here.
    public func openChat(_ check: PassportCheck) async -> String? {
        let account = check.friend.id.lowercased()
        guard openingChats.insert(account).inserted else { return nil }
        defer { openingChats.remove(account) }
        do {
            let conversation = try await service.add(check, n: nil)
            if failedChats.remove(account) != nil { steps[account] = nil }
            return conversation
        } catch {
            failedChats.insert(account)
            steps[account] = .failed(Self.addLine(PassportFailure(error, isOnline: isOnline()), handle: check.friend.handle))
            Haptic.failed.play()
            return nil
        }
    }

    /// The row's failure is of `openChat`, not of an Add.
    public func isChatFailed(_ friend: Friend) -> Bool { failedChats.contains(friend.id.lowercased()) }

    static func addLine(_ failure: PassportFailure, handle: String) -> String {
        switch failure {
        case .offline: MessagesWording.offline
        case .unreachable: MessagesWording.unreachable
        case .rateLimited(let seconds): MessagesLimit.requests.message(retryAfter: seconds)
        default: AddFriendsWording.couldntAdd(handle)
        }
    }

    // MARK: Friend requests

    /// Incoming requests, newest first, with the ones accepted here kept in their place.
    public var requests: [FriendRequest] {
        let live = service.requests.filter { $0.direction == .incoming }
        let liveIDs = Set(live.map(\.id))
        let kept = accepted.values.filter { !liveIDs.contains($0.id) }
        return (live + kept).sorted { $0.receivedAt > $1.receivedAt }
    }

    /// The requests the section shows: three, or all after Show All.
    public var shownRequests: [FriendRequest] {
        let all = requests
        return showsAllRequests ? all : Array(all.prefix(FixedChoices.addFriendsRequestsShown))
    }

    public var hiddenRequestCount: Int { showsAllRequests ? 0 : max(0, requests.count - FixedChoices.addFriendsRequestsShown) }

    /// True once the request was accepted here (its row says Friends or Joined).
    public func isAccepted(_ request: FriendRequest) -> Bool { accepted[request.id] != nil }

    @discardableResult
    public func accept(_ request: FriendRequest) async -> Bool {
        guard await home.accept(request) else { return false }
        accepted[request.id] = request
        announceToVoiceOver(request.isGroup ? AddFriendsWording.joined : AddFriendsWording.friends)
        return true
    }

    public func delete(_ request: FriendRequest) async {
        await home.delete(request)
    }

    // MARK: Requested

    /// People this account asked who have not answered, except the ones asked on this screen
    /// (their rows say so where they were added).
    public var outgoing: [FriendRequest] {
        service.requests.filter { request in
            guard request.direction == .outgoing, !request.isGroup else { return false }
            if case .requested? = steps[request.from.id.lowercased()] { return false }
            // Someone listed under Nearby shows Requested there: one row per person.
            if nearbyPeople.contains(where: { $0.accountID.lowercased() == request.from.id.lowercased() }) { return false }
            return true
        }
    }

    // MARK: People Nearby

    /// The people nearby the section lists: arrival order (a newcomer joins at the end, never
    /// above a row under a finger), and not anyone already in Friend Requests. Never someone
    /// this account blocked: the server leaves them out of its answers, and one heard before the
    /// block (or over Wi-Fi alone) goes the moment the block is made (report-gaps).
    public var nearbyPeople: [NearbySession.Person] {
        guard let nearby else { return [] }
        let asking = Set(requests.map { $0.from.id.lowercased() })
        let blocked = Set(service.blockedAccountIDs.map { $0.lowercased() })
        return nearby.session.people
            .filter { !asking.contains($0.accountID.lowercased()) && !blocked.contains($0.accountID.lowercased()) }
            .sorted { $0.firstHeard == $1.firstHeard ? $0.accountID < $1.accountID : $0.firstHeard < $1.firstHeard }
    }

    public var nearbyPhase: NearbySession.Phase { nearby?.session.phase ?? .unsupported }

    /// Looking a while with nobody found: the row says what to try, and the pulse stops.
    public var nearbyIsQuiet: Bool { nearby?.session.isQuiet ?? false }

    /// Where the user stands with someone nearby, in this screen's terms: People Nearby's own
    /// answer (live adds and accepts), with the conversation of a request sent.
    public func relation(nearby person: NearbySession.Person) -> Relation {
        guard let nearby else { return .none }
        let account = person.accountID.lowercased()
        switch nearby.relation(person) {
        case .none: return .none
        case .adding, .accepting, .checking: return .adding
        case .sent:
            let request = service.requests.first { $0.direction == .outgoing && $0.from.id.lowercased() == account }
            return .requested(conversationID: request?.id)
        case .wantsYou(let requestID):
            let from = Friend(id: person.accountID, handle: person.handle, name: person.name.isEmpty ? nil : person.name)
            let request = service.requests.first { $0.id == requestID }
                ?? FriendRequest(id: requestID, direction: .incoming, from: from, preview: nil, receivedAt: Date())
            return .wantsYou(request)
        case .friends(let conversation): return .friends(conversationID: conversation)
        case .failed(let line): return .failed(line)
        }
    }

    /// Turn On: People Nearby runs from now on whenever Add Friends is on top. The first time,
    /// iOS asks for Local Network.
    public func turnOnNearby() {
        Signposts.signposter.emitEvent(Signposts.addFriendsNearby, "on")
        nearbyOn = true
        defaults.removeObject(forKey: Self.nearbyOffKey)
        apply()
        if nearby?.session.phase == .explaining { nearby?.session.allow() }
    }

    /// Turn Off from the section's menu: the first-time row comes back.
    public func turnOffNearby() {
        Signposts.signposter.emitEvent(Signposts.addFriendsNearby, "off")
        nearbyOn = false
        defaults.set(true, forKey: Self.nearbyOffKey)
        apply()
    }

    /// Add Friends came on screen or left it.
    public func setShown(_ shown: Bool) {
        isShown = shown
        apply()
    }

    /// A sheet over Add Friends (a person card, the scanner, the share sheet): People Nearby
    /// pauses until every one has gone; My Code keeps it (showing a code is an in-person moment).
    public func setCovered(_ covered: Bool, by cover: String = "sheet") {
        if covered { covers.insert(cover) } else { covers.remove(cover) }
        apply()
    }

    /// Plain went to the background or came back.
    public func setActive(_ active: Bool) {
        isActive = active
        apply()
    }

    private func apply() {
        guard let nearby else { return }
        let shows = nearbyOn && isShown && isActive && covers.isEmpty
        guard shows != showsNearby else { return }
        showsNearby = shows
        nearby.setShown(shows)
    }

    /// The Nearby section's first-time row shows: never asked, or turned off.
    public var nearbyAsks: Bool { !nearbyOn || nearby?.session.phase == .explaining }
}
#endif
