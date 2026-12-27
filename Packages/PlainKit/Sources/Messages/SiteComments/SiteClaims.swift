import BrowserCore
import Foundation
import Observation

// Site claims (docs/research/site-claim-design.md; docs/messages-api.md §16b): a person proves a
// site is theirs with a DNS record, and can then manage its comments. Everything here is about
// the signed-in account's own claims; no answer says who holds a site.

/// One claim of this account, as the server answers it. Also what the phone keeps.
public struct SiteClaim: Codable, Hashable, Sendable, Identifiable {
    public enum State: String, Codable, Sendable {
        /// Waiting for the record.
        case pending
        /// The record is there, but someone else holds the site.
        case waiting
        case active
        /// The record went missing: it can come back until `pausedUntil`.
        case paused
        case ended
    }

    /// What the last look found wrong with a pending claim's record.
    public enum Problem: String, Codable, Sendable {
        case noneYet = "none_yet"
        case wrongValue = "wrong_value"
        case alias
        case unreadable
    }

    /// What the owner set for the whole thread.
    public enum Mode: String, Codable, Sendable { case open, slow, off }

    public struct Record: Codable, Hashable, Sendable {
        public var type: String
        /// The name most DNS pages want, relative to the registered domain (`_plain`).
        public var name: String
        public var fullName: String
        public var value: String

        public init(type: String, name: String, fullName: String, value: String) {
            self.type = type
            self.name = name
            self.fullName = fullName
            self.value = value
        }
    }

    public var id: UUID
    /// The thread's key (`nytimes.com`).
    public var host: String
    public var state: State
    public var record: Record?
    public var problem: Problem?
    /// When a pending or waiting claim ends by itself.
    public var expiresAt: Date?
    /// Until when a paused claim's record can come back.
    public var pausedUntil: Date?
    public var endReason: String?
    /// For a waiting claim: the record of whoever holds the site now, to delete.
    public var otherValue: String?
    /// The account can hide, pin and switch the thread now.
    public var canManage: Bool
    public var mode: Mode
    /// The thread is off, and only by this claim: Turn On Comments reopens it.
    public var canTurnOn: Bool

    public init(
        id: UUID, host: String, state: State, record: Record? = nil, problem: Problem? = nil, expiresAt: Date? = nil,
        pausedUntil: Date? = nil, endReason: String? = nil, otherValue: String? = nil, canManage: Bool = false,
        mode: Mode = .open, canTurnOn: Bool = false
    ) {
        self.id = id
        self.host = host
        self.state = state
        self.record = record
        self.problem = problem
        self.expiresAt = expiresAt
        self.pausedUntil = pausedUntil
        self.endReason = endReason
        self.otherValue = otherValue
        self.canManage = canManage
        self.mode = mode
        self.canTurnOn = canTurnOn
    }
}

/// Why a claim call gave no claim.
public enum SiteClaimError: Error, Hashable, Sendable {
    case offline, server, notSignedIn
    /// This site can't be claimed: a public suffix, a site Plain keeps out, not a site's name.
    case notClaimable
    /// Too many new claims today.
    case daily
    /// Too many unfinished claims, or too many sites.
    case open
    /// Plain takes no new sites right now.
    case full
    /// The claim is not there any more.
    case gone
}

/// The claim calls: `SiteClaimsClient` over Messages' signed-in session, a script in tests.
public protocol SiteClaimsCalls: Sendable {
    func list() async throws(SiteClaimError) -> [SiteClaim]
    /// The open claim for `host`, made now if there is none.
    func start(host: String) async throws(SiteClaimError) -> SiteClaim
    /// One look at the record now, within the server's own limits.
    func look(_ id: UUID) async throws(SiteClaimError) -> SiteClaim
    func release(_ id: UUID) async throws(SiteClaimError)
    func setMode(_ mode: SiteClaim.Mode, claim id: UUID) async throws(SiteClaimError) -> SiteClaim
}

/// The claim calls on the server. Each is signed in; the site goes in the body, never in a path.
public struct SiteClaimsClient: SiteClaimsCalls {
    private let session: any SiteCommentsSession & Sendable

    public init(session: any SiteCommentsSession & Sendable) {
        self.session = session
    }

    public func list() async throws(SiteClaimError) -> [SiteClaim] {
        let data = try await send("GET", "/v1/sites/claims")
        guard let answer = try? JSONDecoder().decode(Wire.List.self, from: data) else { throw .server }
        return answer.claims.compactMap(\.value?.value)
    }

    public func start(host: String) async throws(SiteClaimError) -> SiteClaim {
        try claim(await send("POST", "/v1/sites/claims", ["host": host]))
    }

    public func look(_ id: UUID) async throws(SiteClaimError) -> SiteClaim {
        try claim(await send("POST", "/v1/sites/claims/\(id.uuidString.lowercased())/check"))
    }

    public func release(_ id: UUID) async throws(SiteClaimError) {
        _ = try await send("DELETE", "/v1/sites/claims/\(id.uuidString.lowercased())")
    }

    public func setMode(_ mode: SiteClaim.Mode, claim id: UUID) async throws(SiteClaimError) -> SiteClaim {
        try claim(await send("PUT", "/v1/sites/claims/\(id.uuidString.lowercased())/mode", ["mode": mode.rawValue]))
    }

    private func claim(_ data: Data) throws(SiteClaimError) -> SiteClaim {
        guard let claim = (try? JSONDecoder().decode(Wire.Claim.self, from: data))?.value else { throw .server }
        return claim
    }

    private func send(_ method: String, _ path: String, _ body: [String: String]? = nil) async throws(SiteClaimError) -> Data {
        var request = URLRequest(url: session.apiBaseURL.appendingPathComponent(path))
        request.httpMethod = method
        request.setValue(session.clientHeader, forHTTPHeaderField: "Plain-Client")
        request.httpShouldHandleCookies = false
        if let body {
            guard let data = try? JSONEncoder().encode(body) else { throw .server }
            request.httpBody = data
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await session.authorizedData(for: request)
        } catch let error as MessagesError {
            switch error {
            case .notSignedIn, .banned: throw .notSignedIn
            case .offline: throw .offline
            default: throw .server
            }
        } catch {
            if let error = error as? URLError, [.notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .cannotFindHost,
                                                .cannotConnectToHost, .dnsLookupFailed].contains(error.code) { throw .offline }
            throw .server
        }
        guard (200..<300).contains(response.statusCode) else { throw Wire.error(status: response.statusCode, body: data) }
        return data
    }

    enum Wire {
        struct List: Decodable { let claims: [CommentsWire.Lossy<Claim>] }

        struct Claim: Decodable {
            struct Record: Decodable { let type, name, full_name, value: String }
            struct Other: Decodable { let value: String }
            let id: String
            let host: String
            let state: String
            let record: Record?
            let problem: String?
            let expires_at: Int64?
            let paused_until: Int64?
            let end_reason: String?
            let other: Other?
            let can_manage: Bool?
            let mode: String?
            let can_turn_on: Bool?

            var value: SiteClaim? {
                guard let id = UUID(uuidString: id), let state = SiteClaim.State(rawValue: state) else { return nil }
                func date(_ ms: Int64?) -> Date? { ms.map { Date(timeIntervalSince1970: Double($0) / 1000) } }
                return SiteClaim(
                    id: id, host: host, state: state,
                    record: record.map { .init(type: $0.type, name: $0.name, fullName: $0.full_name, value: $0.value) },
                    problem: problem.flatMap(SiteClaim.Problem.init(rawValue:)), expiresAt: date(expires_at),
                    pausedUntil: date(paused_until), endReason: end_reason, otherValue: other?.value,
                    canManage: can_manage == true, mode: mode.flatMap(SiteClaim.Mode.init(rawValue:)) ?? .open,
                    canTurnOn: can_turn_on == true
                )
            }
        }

        struct Failure: Decodable {
            let error: String
            let limit: String?
        }

        static func error(status: Int, body: Data) -> SiteClaimError {
            let failure = try? JSONDecoder().decode(Failure.self, from: body)
            switch failure?.error {
            case "not_claimable", "bad_host": return .notClaimable
            case "session_invalid", "device_required", "handle_required", "account_banned": return .notSignedIn
            case "not_found": return .gone
            case "rate_limited":
                switch failure?.limit {
                case "daily": return .daily
                case "open", "held": return .open
                case "server": return .full
                default: return .server
                }
            default: return .server
            }
        }
    }
}

/// Whose claims these are: Messages' account in the app, a script in tests.
@MainActor public protocol SiteClaimsAccount: AnyObject {
    /// The signed-in account's id. Observable.
    var sessionAccountID: String? { get }
}

extension MessagesService: SiteClaimsAccount {}

/// This account's claims: the one owner of what the claim screen, the Passport's Sites, and the
/// thread's menus show. The phone keeps a copy, so a thread knows its owner the moment it opens
/// and asks the server nothing for a site that is not in it: opening a thread sends no signed-in
/// request that would tie the account to the site read. The copy is one small file, read on the
/// first use and written off the main thread. Sign Out erases it; Clear History and Data leaves it,
/// as it leaves the account's other data.
@MainActor @Observable public final class SiteClaims {
    /// The claims and whose they are; another account's are never shown.
    private var stored: [SiteClaim] = []
    private var owner: String?
    /// The server answered the list for this account at least once (now, or in the kept copy).
    private var isKnown = false

    @ObservationIgnored private let account: any SiteClaimsAccount
    @ObservationIgnored private let calls: any SiteClaimsCalls
    @ObservationIgnored private let file: SiteClaimsFile
    @ObservationIgnored private var loading: Task<Void, Never>?
    /// Raised by every answer that changed the claims: a list asked for before one is not taken.
    @ObservationIgnored private var generation = 0
    /// Requests in the order they were made; an answer older than the one shown is not taken.
    @ObservationIgnored private var asked = 0
    @ObservationIgnored private var newestList = 0
    @ObservationIgnored private var newest: [UUID: Int] = [:]
    /// Let go here: no late answer brings one back.
    @ObservationIgnored private var released: Set<UUID> = []
    @ObservationIgnored private var writes = 0

    /// The site whose claim screen is up: its push says nothing the screen does not.
    @ObservationIgnored public var onScreen: String?

    public init(account: any SiteClaimsAccount, calls: any SiteClaimsCalls, directory: URL? = nil) {
        self.account = account
        self.calls = calls
        file = SiteClaimsFile(directory: directory)
    }

    @ObservationIgnored private static var shared: [ObjectIdentifier: SiteClaims] = [:]

    /// The app's one list per Messages service: the thread, the claim screen and the Passport
    /// show the same claims.
    public static func shared(for messages: MessagesService) -> SiteClaims {
        let key = ObjectIdentifier(messages)
        if let claims = shared[key] { return claims }
        let claims = SiteClaims(account: messages, calls: SiteClaimsClient(session: messages))
        shared[key] = claims
        return claims
    }

    /// The app's data folder, once known. Until then the claims are kept in memory only.
    public func use(directory: URL) async {
        await file.use(directory: directory)
        await loading?.value
        guard let owner else { return }
        // Asked for before the folder was known: what the server said is kept now, and a copy
        // that could not be read then is read.
        if isKnown { keep(stored, for: owner) } else { self.owner = nil; await prepare() }
    }

    /// The signed-in account's claims: open ones first, by site.
    public var list: [SiteClaim] {
        guard let owner, owner == account.sessionAccountID else { return [] }
        return stored
    }

    /// The claim for a site: the open one, else the newest that ended.
    public func claim(for host: String) -> SiteClaim? {
        let own = list.filter { $0.host == host }
        return own.first { $0.state != .ended } ?? own.first
    }

    /// The server or the kept copy has said what this account claims.
    public var hasAnswer: Bool { isKnown && owner == account.sessionAccountID }

    // MARK: Reading

    /// Reads the kept copy, once per account. No request.
    public func prepare() async {
        // Again when the account changed while its copy was read.
        while let id = account.sessionAccountID, owner != id {
            if let loading {
                await loading.value
                continue
            }
            let task = Task { [file] in
                let kept = await file.read(account: id)
                self.loading = nil
                guard self.account.sessionAccountID == id, self.owner != id else { return }
                self.owner = id
                self.stored = Self.ordered(kept ?? [])
                self.isKnown = kept != nil
            }
            loading = task
            await task.value
        }
    }

    /// The account's claims from the server, unless the phone already knows them: a sign-in on a
    /// new phone.
    public func fetchIfUnknown() async {
        await prepare()
        if account.sessionAccountID != nil, !isKnown { _ = await refresh() }
    }

    /// A thread opened: its claim read anew if the account has one, else nothing is asked.
    public func refresh(ifClaims host: String) async {
        await prepare()
        if claim(for: host) != nil { _ = await refresh() }
    }

    /// The whole list from the server. False: it did not answer, and the list stays as it was.
    @discardableResult public func refresh() async -> Bool {
        await prepare()
        guard let id = account.sessionAccountID else { return false }
        let mine = generation
        asked += 1
        let order = asked
        guard let answer = try? await calls.list(), account.sessionAccountID == id else { return false }
        // A claim changed while the list was on its way: that answer is the newer one.
        guard mine == generation, order > newestList else { return true }
        newestList = order
        isKnown = true
        // The server's order is by age: of a site's ended claims the newest comes first here.
        keep(answer.reversed(), for: id)
        return true
    }

    // MARK: Changing

    public func start(host: String) async throws(SiteClaimError) -> SiteClaim {
        try await take { [calls] () async throws(SiteClaimError) in try await calls.start(host: host) }
    }

    public func look(_ claim: SiteClaim) async throws(SiteClaimError) -> SiteClaim {
        try await take { [calls] () async throws(SiteClaimError) in try await calls.look(claim.id) }
    }

    public func setMode(_ mode: SiteClaim.Mode, of claim: SiteClaim) async throws(SiteClaimError) -> SiteClaim {
        try await take { [calls] () async throws(SiteClaimError) in try await calls.setMode(mode, claim: claim.id) }
    }

    /// Stop Managing, or a claim nobody finished put away: it leaves the list.
    public func release(_ claim: SiteClaim) async throws(SiteClaimError) {
        await prepare()
        guard let id = account.sessionAccountID else { throw .notSignedIn }
        do throws(SiteClaimError) { try await calls.release(claim.id) } catch {
            guard error == .gone else { throw error }
        }
        released.insert(claim.id)
        await prepare()
        guard account.sessionAccountID == id, owner == id else { return }
        generation += 1
        keep(stored.filter { $0.id != claim.id }, for: id)
    }

    /// Sign Out.
    public func erase() async {
        generation += 1
        (stored, owner, isKnown) = ([], nil, false)
        writes += 1
        await file.erase(writes)
    }

    /// One claim's answer, put in the list if the account that asked is still signed in.
    private func take(_ call: () async throws(SiteClaimError) -> SiteClaim) async throws(SiteClaimError) -> SiteClaim {
        await prepare()
        guard let id = account.sessionAccountID else { throw .notSignedIn }
        asked += 1
        let order = asked
        let claim: SiteClaim
        do throws(SiteClaimError) { claim = try await call() } catch {
            // The claim is gone on the server: the list says what is there.
            if error == .gone { Task { await self.refresh() } }
            throw error
        }
        // Another account may have come and gone meanwhile: its claims are not this one's.
        await prepare()
        guard account.sessionAccountID == id, owner == id else { throw .notSignedIn }
        guard !released.contains(claim.id) else { throw .gone }
        guard order > newest[claim.id] ?? 0 else { return stored.first { $0.id == claim.id } ?? claim }
        newest[claim.id] = order
        generation += 1
        keep([claim] + stored.filter { $0.id != claim.id }, for: id)
        // One claim is not the whole list.
        if !isKnown { Task { await self.refresh() } }
        return claim
    }

    private func keep(_ claims: [SiteClaim], for id: String) {
        let claims = Self.ordered(claims)
        if stored != claims { stored = claims }
        owner = id
        guard isKnown else { return }
        writes += 1
        Task { [file, writes] in await file.write(claims, account: id, writes) }
    }

    /// Open claims first, each group by its site; a site's ended ones stay in the order given,
    /// which is the newest first.
    private static func ordered(_ claims: [SiteClaim]) -> [SiteClaim] {
        claims.enumerated().sorted { a, b in
            let ended = (a.element.state == .ended, b.element.state == .ended)
            if ended.0 != ended.1 { return ended.1 }
            if a.element.host != b.element.host { return a.element.host < b.element.host }
            return a.offset < b.offset
        }.map(\.element)
    }
}

/// The kept copy: one small file beside the liked comments'. Off the main thread.
actor SiteClaimsFile {
    private struct Stored: Codable {
        var account: String
        var claims: [SiteClaim]
    }

    private var file: URL?
    /// The newest write or erase: an older one that comes later changes nothing.
    private var latest = 0

    init(directory: URL?) {
        file = directory.map(Self.file)
    }

    private static func file(in directory: URL) -> URL {
        directory.appendingPathComponent("SiteComments", isDirectory: true).appendingPathComponent("claims.json")
    }

    func use(directory: URL) { file = Self.file(in: directory) }

    /// Nil: nothing kept for this account. Another account's copy is erased.
    func read(account: String) -> [SiteClaim]? {
        guard let file, let data = try? Data(contentsOf: file) else { return nil }
        guard let stored = try? JSONDecoder().decode(Stored.self, from: data), stored.account == account else {
            try? FileManager.default.removeItem(at: file)
            return nil
        }
        return stored.claims
    }

    func write(_ claims: [SiteClaim], account: String, _ generation: Int) {
        guard generation > latest else { return }
        latest = generation
        guard let file, let data = try? JSONEncoder().encode(Stored(account: account, claims: claims)) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func erase(_ generation: Int) {
        latest = max(latest, generation)
        if let file { try? FileManager.default.removeItem(at: file) }
    }
}
