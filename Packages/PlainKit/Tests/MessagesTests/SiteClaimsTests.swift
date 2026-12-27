import BrowserCore
import Foundation
@testable import Messages
import Testing
import UserNotifications

/// This account's site claims (docs/research/site-claim-design.md; docs/messages-api.md §16b):
/// the wire, the one list, its kept copy, and the push.
@MainActor @Suite struct SiteClaimsTests {
    final class Account: SiteClaimsAccount {
        var sessionAccountID: String?
        init(_ id: String?) { sessionAccountID = id }
    }

    final class Session: SiteCommentsSession, @unchecked Sendable {
        let apiBaseURL = URL(string: "https://api.example.test")!
        let clientHeader = "ios/1/1"
        private let lock = NSLock()
        private var sent: [String] = []
        private let answer: @Sendable (URLRequest) throws -> (Int, String)

        init(_ answer: @escaping @Sendable (URLRequest) throws -> (Int, String)) { self.answer = answer }

        var requests: [String] { lock.withLock { sent } }

        func authorizedData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let body = request.httpBody.map { String(decoding: $0, as: UTF8.self) } ?? ""
            lock.withLock { sent.append("\(request.httpMethod ?? "") \(request.url!.path) \(body)") }
            let (status, text) = try answer(request)
            return (Data(text.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    /// Answers from a list, and can hold `list` open.
    actor Calls: SiteClaimsCalls {
        var claims: [SiteClaim]
        private(set) var lists = 0
        private var hold: CheckedContinuation<Void, Never>?
        private var holds = false
        private var held: CheckedContinuation<Void, Never>?

        init(_ claims: [SiteClaim]) { self.claims = claims }

        func holdNextList() { holds = true }
        func set(_ claims: [SiteClaim]) { self.claims = claims }
        func untilHeld() async { if hold == nil { await withCheckedContinuation { held = $0 } } }
        func letGo() { hold?.resume(); hold = nil }

        func list() async throws(SiteClaimError) -> [SiteClaim] {
            lists += 1
            let answer = claims
            if holds {
                holds = false
                await withCheckedContinuation { hold = $0; held?.resume(); held = nil }
            }
            return answer
        }
        func start(host: String) async throws(SiteClaimError) -> SiteClaim {
            let claim = SiteClaimsTests.claim(host, .pending)
            claims.append(claim)
            return claim
        }
        func look(_ id: UUID) async throws(SiteClaimError) -> SiteClaim {
            guard let claim = claims.first(where: { $0.id == id }) else { throw .gone }
            if holds {
                holds = false
                await withCheckedContinuation { hold = $0; held?.resume(); held = nil }
            }
            return claim
        }
        func release(_ id: UUID) async throws(SiteClaimError) { claims.removeAll { $0.id == id } }
        func setMode(_ mode: SiteClaim.Mode, claim id: UUID) async throws(SiteClaimError) -> SiteClaim { try await look(id) }
    }

    nonisolated static func claim(_ host: String, _ state: SiteClaim.State) -> SiteClaim {
        SiteClaim(id: UUID(), host: host, state: state, canManage: state == .active)
    }

    private static func folder() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("plain-claims-\(UUID().uuidString)")
    }

    // MARK: The wire

    @Test func aClaimDecodesWithItsRecordAndTimes() async throws {
        let session = Session { _ in
            (201, """
            {"id":"0193b000-0000-7000-8000-000000000001","host":"nytimes.com","state":"pending","record":{"type":"TXT","name":"_plain",
            "full_name":"_plain.nytimes.com","value":"plain-site=ABC"},"problem":"wrong_value","expires_at":1796385600000,"mode":"open"}
            """)
        }
        let claim = try await SiteClaimsClient(session: session).start(host: "nytimes.com")
        #expect(claim.state == .pending && claim.problem == .wrongValue && !claim.canManage && claim.mode == .open)
        #expect(claim.record?.fullName == "_plain.nytimes.com" && claim.record?.value == "plain-site=ABC")
        #expect(claim.expiresAt == Date(timeIntervalSince1970: 1_796_385_600))
        #expect(session.requests == [#"POST /v1/sites/claims {"host":"nytimes.com"}"#])
    }

    /// A state a later server adds costs one claim, never the list.
    @Test func aListKeepsWhatItCanRead() async throws {
        let session = Session { _ in
            (200, """
            {"claims":[{"id":"0193b000-0000-7000-8000-000000000001","host":"a.com","state":"active","can_manage":true,"mode":"slow"},
            {"id":"0193b000-0000-7000-8000-000000000002","host":"b.com","state":"later"},{"host":3}]}
            """)
        }
        let claims = try await SiteClaimsClient(session: session).list()
        #expect(claims.map(\.host) == ["a.com"] && claims[0].canManage && claims[0].mode == .slow)
    }

    @Test(arguments: [
        (403, #"{"error":"not_claimable"}"#, SiteClaimError.notClaimable), (400, #"{"error":"bad_host"}"#, .notClaimable),
        (429, #"{"error":"rate_limited","limit":"daily"}"#, .daily), (429, #"{"error":"rate_limited","limit":"open"}"#, .open),
        (429, #"{"error":"rate_limited","limit":"held"}"#, .open), (429, #"{"error":"rate_limited","limit":"server"}"#, .full),
        (404, #"{"error":"not_found"}"#, .gone), (503, "", .server),
    ])
    func aRefusalSaysWhy(status: Int, body: String, error: SiteClaimError) async {
        await #expect(throws: error) { try await SiteClaimsClient(session: Session { _ in (status, body) }).start(host: "a.com") }
    }

    @Test func offlineIsOffline() async {
        await #expect(throws: SiteClaimError.offline) {
            try await SiteClaimsClient(session: Session { _ in throw URLError(.notConnectedToInternet) }).list()
        }
    }

    // MARK: The list

    /// The kept copy answers a new launch with no request, and only for its own account.
    @Test func theCopyIsKeptForOneAccount() async throws {
        let folder = Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let calls = Calls([Self.claim("nytimes.com", .active)])
        let first = SiteClaims(account: Account("a"), calls: calls, directory: folder)
        await first.fetchIfUnknown()
        #expect(first.claim(for: "nytimes.com")?.canManage == true)
        let file = folder.appendingPathComponent("SiteComments/claims.json")
        // The write is off the main thread and tells nobody: a poll, stopped after 30 s.
        let deadline = ContinuousClock.now + .seconds(30)
        while !FileManager.default.fileExists(atPath: file.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        let again = SiteClaims(account: Account("a"), calls: calls, directory: folder)
        await again.fetchIfUnknown()
        #expect(again.list.map(\.host) == ["nytimes.com"])
        #expect(await calls.lists == 1)

        let other = SiteClaims(account: Account("b"), calls: Calls([]), directory: folder)
        await other.prepare()
        #expect(other.list.isEmpty && !other.hasAnswer)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    /// A list the server gave before the app's folder was known is kept once it is.
    @Test func aListReadBeforeTheFolderIsKept() async throws {
        let folder = Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = SiteClaims(account: Account("a"), calls: Calls([Self.claim("nytimes.com", .active)]))
        await first.refresh()
        await first.use(directory: folder)
        let file = folder.appendingPathComponent("SiteComments/claims.json")
        let deadline = ContinuousClock.now + .seconds(30)
        while !FileManager.default.fileExists(atPath: file.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        // And a thread opened before the folder was known has its copy after it.
        let again = SiteClaims(account: Account("a"), calls: Calls([]))
        await again.prepare()
        #expect(again.list.isEmpty)
        await again.use(directory: folder)
        #expect(again.list.map(\.host) == ["nytimes.com"])
    }

    /// Opening a thread asks the server about the account's claims only for a site it claims:
    /// any other read stays without the account.
    @Test func aThreadOfAnotherSiteAsksNothing() async {
        let calls = Calls([Self.claim("nytimes.com", .active)])
        let claims = SiteClaims(account: Account("a"), calls: calls)
        await claims.refresh()
        await claims.refresh(ifClaims: "example.com")
        #expect(await calls.lists == 1)
        await claims.refresh(ifClaims: "nytimes.com")
        #expect(await calls.lists == 2)
    }

    @Test func anotherAccountNeverSeesTheClaims() async {
        let account = Account("a")
        let claims = SiteClaims(account: account, calls: Calls([Self.claim("nytimes.com", .active)]))
        await claims.refresh()
        account.sessionAccountID = "b"
        #expect(claims.list.isEmpty && claims.claim(for: "nytimes.com") == nil)
        account.sessionAccountID = nil
        #expect(claims.list.isEmpty)
        await #expect(throws: SiteClaimError.notSignedIn) { try await claims.start(host: "a.com") }
    }

    /// A list asked for before a claim began never takes the new claim away.
    @Test func anOlderListNeverUndoesANewerAnswer() async throws {
        let calls = Calls([])
        let claims = SiteClaims(account: Account("a"), calls: calls)
        await claims.prepare()
        await calls.holdNextList()
        let refresh = Task { await claims.refresh() }
        await calls.untilHeld()
        _ = try await claims.start(host: "nytimes.com")
        await calls.letGo()
        _ = await refresh.value
        #expect(claims.list.map(\.host) == ["nytimes.com"])
    }

    /// A look that ends after the site was let go never brings it back.
    @Test func aLateLookNeverBringsAReleasedClaimBack() async throws {
        let calls = Calls([Self.claim("nytimes.com", .pending)])
        let claims = SiteClaims(account: Account("a"), calls: calls)
        await claims.refresh()
        let claim = try #require(claims.claim(for: "nytimes.com"))
        await calls.holdNextList()
        let look = Task { try? await claims.look(claim) }
        await calls.untilHeld()
        try await claims.release(claim)
        await calls.letGo()
        #expect(await look.value == nil)
        #expect(claims.list.isEmpty)
    }

    /// Two lists at once: the older answer never keeps the newer one out.
    @Test func theNewerListWins() async throws {
        let calls = Calls([])
        let claims = SiteClaims(account: Account("a"), calls: calls)
        await calls.holdNextList()
        let older = Task { await claims.refresh() }
        await calls.untilHeld()
        await calls.set([Self.claim("nytimes.com", .active)])
        await claims.refresh()
        await calls.letGo()
        _ = await older.value
        #expect(claims.list.map(\.host) == ["nytimes.com"])
    }

    @Test func anOpenClaimComesBeforeAnEndedOne() async throws {
        let calls = Calls([Self.claim("a.com", .ended), Self.claim("a.com", .pending), Self.claim("b.com", .active)])
        let claims = SiteClaims(account: Account("a"), calls: calls)
        await claims.refresh()
        #expect(claims.claim(for: "a.com")?.state == .pending)
        #expect(claims.list.map(\.state) == [.pending, .active, .ended])
        try await claims.release(#require(claims.claim(for: "b.com")))
        #expect(claims.claim(for: "b.com") == nil)
        await claims.erase()
        #expect(claims.list.isEmpty && !claims.hasAnswer)
    }

    // MARK: The push

    #if os(iOS)
    @Test func aTapOnAClaimsPushOpensItsSite() async {
        var sites: [String] = [], notices = 0, updates = 0
        let delegate = MessagesNotifications(
            service: .preview(), secrets: nil, environment: nil, outbox: nil, registerForRemote: {}, keepAlive: { {} },
            open: { _ in }, openNotices: { notices += 1 }, openSite: { sites.append($0) }, siteUpdated: { updates += 1 }
        )
        let push: [AnyHashable: Any] = [
            "aps": ["alert": ["title": "Plain", "loc-key": "%@ is yours to manage.", "loc-args": ["nytimes.com"]]], "site": "nytimes.com",
        ]
        await delegate.respond(to: .init(category: "", userInfo: push, action: UNNotificationDefaultActionIdentifier))
        #expect(sites == ["nytimes.com"] && notices == 0)
        await delegate.respond(to: .init(category: "", userInfo: push, action: UNNotificationDismissActionIdentifier))
        // Not a thread's key, or another kind of row: nothing opens.
        await delegate.respond(to: .init(category: "", userInfo: ["site": "https://evil.example/x"], action: UNNotificationDefaultActionIdentifier))
        #expect(MessagesNotifications.site(category: NotificationChoices.category, userInfo: push) == nil)
        #expect(sites == ["nytimes.com"])
        delegate.presented(isAccountUpdate: false, site: "nytimes.com")
        #expect(updates == 1)
    }
    #endif
}
