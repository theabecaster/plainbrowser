import BrowserCore
import Foundation
import Network
@testable import Messages
import Synchronization
import Testing

/// A request that got nothing back from a dead connection sends the next ones to a new session.
@Suite struct FreshSessionTests {
    @Test func theRequestAfterADeadConnectionIsAnswered() async throws {
        let link = Link { $0 == 1 ? .timeOut : .answer }
        await link.expectTimeOut()
        #expect(try await link.send() == 2)
        #expect(try await link.send() == 2)
        #expect(link.sessions == 2)
    }

    @Test func aSlowLinkThatAnswersKeepsItsSession() async throws {
        let link = Link { _ in .answer }
        let slow = Task { try await link.send(.hold("slow")) }
        await link.held("slow")
        #expect(try await link.send() == 1)
        link.release("slow", .timeOut)
        await #expect(throws: URLError.self) { try await slow.value }
        #expect(try await link.send() == 1)
        #expect(link.sessions == 1)
    }

    /// Each host has connections of its own: a download that runs says nothing of the server's.
    @Test(arguments: ["files.invalid", "fake.invalid:8443"])
    func anAnswerFromAnotherHostDoesNotKeepTheSession(_ other: String) async throws {
        let link = Link { _ in .answer }
        let dead = Task { try await link.send(.hold("dead")) }
        await link.held("dead")
        #expect(try await link.send(to: other) == 1)
        link.release("dead", .timeOut)
        await #expect(throws: URLError.self) { try await dead.value }
        #expect(try await link.send() == 2)
        #expect(try await link.send(to: other) == 2)
        #expect(link.sessions == 2)
    }

    /// An answer from before the request began says nothing of the connection now.
    @Test func anOlderAnswerDoesNotKeepTheSession() async throws {
        let link = Link { _ in .answer }
        #expect(try await link.send() == 1)
        await link.expectTimeOut(.timeOut)
        #expect(try await link.send() == 2)
    }

    @Test func aTimeOutInsideAnAnswerKeepsTheSession() async throws {
        let link = Link { _ in .answer }
        await link.expectTimeOut(.timeOutInside)
        #expect(try await link.send() == 1)
    }

    @Test func otherFailuresKeepTheSession() async throws {
        let link = Link { _ in .answer }
        for code in [URLError.Code.notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost] {
            await #expect(throws: URLError.self) { _ = try await link.send(.fail(code)) }
        }
        #expect(try await link.send() == 1)
    }

    @Test func requestsThatTimeOutTogetherRenewOnce() async throws {
        let link = Link { _ in .answer }
        let names = (0..<8).map { "together \($0)" }
        let tasks = names.map { name in Task { try await link.send(.hold(name)) } }
        for name in names { await link.held(name) }
        link.release(names[0], .timeOut)
        await #expect(throws: URLError.self) { try await tasks[0].value }
        #expect(link.sessions == 2)
        // The others end past the limit, so it is not what keeps them from a second renewal.
        link.advance(FixedChoices.messagesSessionRenewalInterval)
        for name in names.dropFirst() { link.release(name, .timeOut) }
        for task in tasks.dropFirst() { await #expect(throws: URLError.self) { try await task.value } }
        #expect(try await link.send() == 2)
        #expect(link.sessions == 2)
    }

    @Test func aLateAnswerInTheOldSessionArrives() async throws {
        let link = Link { _ in .answer }
        let late = Task { try await link.send(.hold("late")) }
        await link.held("late")
        await link.expectTimeOut(.timeOut)
        #expect(try await link.send() == 2)
        #expect(link.transport.requests.retiredCount == 1)
        link.release("late", .answer)
        #expect(try await late.value == 1)
        try await eventually("the old session is closed") { link.transport.requests.retiredCount == 0 }
        // Nor does its end touch the new one.
        #expect(try await link.send() == 2)
    }

    @Test func aSessionIsNotRenewedTooOften() async throws {
        let link = Link { _ in .timeOut }
        await link.expectTimeOut()
        await link.expectTimeOut()
        #expect(link.sessions == 2)
        link.advance(FixedChoices.messagesSessionRenewalInterval - .seconds(1))
        await link.expectTimeOut()
        #expect(link.sessions == 2)
        link.advance(.seconds(1))
        await link.expectTimeOut()
        #expect(link.sessions == 3)
    }

    @Test func aConnectionThatDiesSoonAfterAnAnswerIsReplacedToo() async throws {
        let link = Link { $0 == 1 ? .timeOut : .answer }
        await link.expectTimeOut()
        #expect(try await link.send() == 2)
        await link.expectTimeOut(.timeOut)
        #expect(try await link.send() == 3)
    }

    /// On a slow link small requests are answered and large ones time out.
    @Test func aLargeRequestKeepsToTheLimit() async throws {
        let link = Link { $0 == 1 ? .timeOut : .answer }
        await link.expectTimeOut()
        #expect(try await link.send() == 2)
        await link.expectTimeOut(.timeOut, body: 12_000)
        #expect(try await link.send() == 2)
        link.advance(FixedChoices.messagesSessionRenewalInterval)
        await link.expectTimeOut(.timeOut, body: 12_000)
        #expect(try await link.send() == 3)
    }

    /// A request can get its task just before another one's time-out retires the session.
    @Test func aTaskStartedInARetiredSessionStillEnds() async throws {
        final class Ends: NSObject, URLSessionDataDelegate, Sendable {
            let seen = Mutex<[String]>([])
            func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
                seen.withLock { $0.append(error == nil ? "answered" : "failed") }
            }
            func urlSession(_ session: URLSession, didBecomeInvalidWithError error: (any Error)?) {
                seen.withLock { $0.append("closed") }
            }
        }
        let link = Link { _ in .answer }
        let ends = Ends()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Stub.self]
        configuration.httpAdditionalHeaders = ["X-Link": link.id, "X-Session": "1"]
        let session = URLSession(configuration: configuration, delegate: ends, delegateQueue: nil)
        let task = session.dataTask(with: Link.url)
        session.finishTasksAndInvalidate()
        task.resume()
        try await eventually("the session is closed") { ends.seen.withLock { $0.contains("closed") } }
        #expect(ends.seen.withLock { $0 } == ["answered", "closed"])
        withExtendedLifetime(link) {}
    }

    @Test func nothingOutlivesTheTransport() async throws {
        final class Left: @unchecked Sendable {
            weak var requests: RequestSessions?
            weak var session: URLSession?
            weak var partSession: URLSession?
        }
        let left = Left()
        func use() async throws {
            let link = Link { _ in .answer }
            #expect(try await link.send() == 1)
            left.requests = link.transport.requests
            left.session = link.transport.requests.session
            left.partSession = link.transport.partRequests.session
            #expect(left.requests != nil && left.session != nil && left.partSession != nil)
        }
        try await use()
        try await eventually("the transport and its sessions are gone") { left.requests == nil && left.session == nil && left.partSession == nil }
    }

    /// Requests start while sessions are renewed: none lands in a session that takes no more, and
    /// every old session closes, one with a request cancelled before its start too.
    @Test func manyRenewalsLeaveNothingBehind() async throws {
        let link = Link { _ in .answer }
        for _ in 0..<40 {
            link.advance(FixedChoices.messagesSessionRenewalInterval)
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await link.expectTimeOut(.timeOut) }
                for _ in 0..<4 { group.addTask { _ = try? await link.send(.timeOut) } }
                group.addTask {
                    let early = Task { try await link.send() }
                    early.cancel()
                    _ = await early.result
                }
            }
        }
        #expect(link.sessions > 20)
        try await eventually("every old session is closed") { link.transport.requests.retiredCount == 0 }
        link.advance(FixedChoices.messagesSessionRenewalInterval)
        #expect(try await link.send() == link.sessions)
    }

    /// Whatever connection the last try had, the next has its own, and the other requests keep theirs.
    @Test func eachTryForALargeRowHasItsOwnConnection() async throws {
        let link = Link { $0 == 2 ? .timeOut : .answer }
        #expect(try await link.send() == 1)
        await #expect(throws: URLError.self) { try await link.sendForLargeRow() }
        #expect(try await link.sendForLargeRow() == 3)
        #expect(try await link.sendForLargeRow() == 4)
        #expect(try await link.send() == 1)
        #expect(link.sessions == 4)
    }

    /// A server that takes the connection and never says a word, as a link that went silent.
    @Test func aRequestWhoseConnectionNeverCameUpSaysSo() async throws {
        let listener = try NWListener(using: .tcp, on: .any)
        let taken = Mutex<[NWConnection]>([])
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            taken.withLock { $0.append(connection) }
        }
        listener.start(queue: .global())
        defer {
            listener.cancel()
            taken.withLock { $0.forEach { $0.cancel() } }
        }
        try await eventually("it listens") { listener.port.map { $0.rawValue > 0 } ?? false }
        let port = try #require(listener.port).rawValue
        var request = URLRequest(url: try #require(URL(string: "https://127.0.0.1:\(port)")))
        request.timeoutInterval = 1
        do {
            _ = try await URLSessionTransport().timedData(for: request, forLargeRow: false)
            Issue.record("answered")
        } catch {
            #expect(PageSize.isCutOff(error))
            #expect(!PageSize.isOfThePage(error))
        }
    }

    // MARK: The parts' own session

    @Test func partsAndTextsRenewApart() async throws {
        let link = Link { _ in .answer }
        await link.expectTimeOut(.timeOut, body: 12_000, isPart: true)
        #expect(link.partSessions == 2 && link.sessions == 1)
        #expect(try await link.send() == 1)
        // The limit of one does not hold the other.
        await link.expectTimeOut(.timeOut)
        #expect(link.partSessions == 2 && link.sessions == 2)
        #expect(try await link.send(isPart: true) == 2)
    }

    /// A text that is answered says nothing of the connection the parts are on.
    @Test func anAnsweredTextDoesNotKeepADeadPartSession() async throws {
        let link = Link { _ in .answer }
        let part = Task { try await link.send(.hold("part"), body: 12_000, isPart: true) }
        await link.held("part")
        #expect(try await link.send() == 1)
        link.release("part", .timeOut)
        await #expect(throws: URLError.self) { try await part.value }
        #expect(try await link.send(isPart: true) == 2)
    }

    /// Without an answer in between, the second dead connection is replaced once the limit has passed.
    @Test func twoDeadPartConnectionsInARow() async throws {
        let link = Link { $0 <= 2 ? .timeOut : .answer }
        await link.expectTimeOut(body: 12_000, isPart: true)
        await link.expectTimeOut(isPart: true)
        await link.expectTimeOut(body: 12_000, isPart: true)
        #expect(link.partSessions == 2)
        link.advance(FixedChoices.messagesSessionRenewalInterval)
        await link.expectTimeOut(isPart: true)
        #expect(try await link.send(body: 12_000, isPart: true) == 3)
    }

    /// With one, both are replaced at once: a part's time limit follows its size.
    @Test func twoDeadPartConnectionsWithAnAnswerInBetween() async throws {
        let link = Link { _ in .answer }
        await link.expectTimeOut(.timeOut, body: 8192, isPart: true)
        #expect(try await link.send(isPart: true) == 2)
        await link.expectTimeOut(.timeOut, body: 8192, isPart: true)
        #expect(try await link.send(isPart: true) == 3)
    }

    /// Whatever the size, an answer since the part began shows that the connection lives.
    @Test func aSlowLinkThatAnswersKeepsItsPartSession() async throws {
        let link = Link { _ in .answer }
        #expect(try await link.send(isPart: true) == 1)
        let part = Task { try await link.send(.hold("part"), body: 8192, isPart: true) }
        await link.held("part")
        #expect(try await link.send(isPart: true) == 1)
        link.release("part", .timeOut)
        await #expect(throws: URLError.self) { try await part.value }
        await link.expectTimeOut(.timeOutInside, body: 8192, isPart: true)
        #expect(try await link.send(isPart: true) == 1)
    }

    /// With the pages of a list: the time-out asks for fewer rows, and quick pages in the new
    /// session bring the whole page back.
    @Test func aPageCutOffOnADeadConnectionGrowsBack() async throws {
        let link = Link { $0 == 1 ? .timeOut : .answer }
        let api = MessagesAPI(baseURL: Link.url, clientHeader: "ios/1/1", transport: link.transport)
        let size = PageSize(whole: 200)
        func page() async throws(APIError) -> MessagesEngine.HistoryWire.Page {
            try await api.page("/page?limit=", size: size, token: nil)
        }
        await #expect(throws: APIError.self) { _ = try await page() }
        #expect(size.rows == 25)
        // The first page quick enough for 200 rows in `messagesPageRoom` brings them back. On a busy Mac
        // one may take seconds.
        let quick = FixedChoices.messagesPageRoom * 25 / 200
        var took = Duration.zero
        repeat {
            let asked = ContinuousClock.now
            #expect(try await page().records.count == 25)
            took = ContinuousClock.now - asked
        } while took > quick && size.rows == 25
        #expect(size.rows == 200)
        #expect(try await page().records.count == 200)
        #expect(link.sessions == 2)
    }
}

/// A transport over `Stub`. `answers` says what a request without a wish of its own meets in each
/// session, counted from 1.
private final class Link: Sendable {
    enum Meets: Sendable {
        case answer, timeOut, timeOutInside
        case fail(URLError.Code)
        case hold(String)
    }

    static let url = URL(string: "https://fake.invalid")!
    /// Weak, or no transport would ever go.
    private struct Known { weak var link: Link? }
    private static let all = Mutex<[String: Known]>([:])
    static func known(_ id: String) -> Link? { all.withLock { $0[id]?.link } }

    let id = UUID().uuidString
    let answers: @Sendable (Int) -> Meets
    let transport: URLSessionTransport
    private let made: Counter
    private let madeForParts: Counter
    private let clock: Clock
    private let wishes = Mutex<[String: Meets]>([:])
    private let lock = NSLock()
    private nonisolated(unsafe) var waiting: [String: Stub] = [:]

    private final class Counter: Sendable { let value = Mutex(0) }
    private final class Clock: Sendable { let value = Mutex(ContinuousClock.now) }

    init(answers: @escaping @Sendable (Int) -> Meets) {
        self.answers = answers
        let made = Counter(), madeForParts = Counter(), clock = Clock(), id = id
        self.made = made
        self.madeForParts = madeForParts
        self.clock = clock
        transport = URLSessionTransport(
            protocolClasses: [Stub.self],
            eachRequestSession: { configuration in
                let number = made.value.withLock { (n: inout Int) -> Int in n += 1; return n }
                configuration.httpAdditionalHeaders = ["X-Link": id, "X-Session": String(number)]
            },
            eachPartSession: { configuration in
                let number = madeForParts.value.withLock { (n: inout Int) -> Int in n += 1; return n }
                configuration.httpAdditionalHeaders = ["X-Link": id, "X-Session": String(number)]
            },
            // Each look is a little later, so no two events share a moment.
            now: { clock.value.withLock { (t: inout ContinuousClock.Instant) -> ContinuousClock.Instant in t += .microseconds(1); return t } }
        )
        Self.all.withLock { $0[id] = Known(link: self) }
    }

    deinit { Self.all.withLock { _ = $0.removeValue(forKey: id) } }

    var sessions: Int { made.value.withLock { $0 } }
    var partSessions: Int { madeForParts.value.withLock { $0 } }
    func advance(_ time: Duration) { clock.value.withLock { $0 += time } }

    /// The number of the session that was answered.
    @discardableResult
    func send(_ wish: Meets? = nil, to host: String = "fake.invalid", body: Int = 0, isPart: Bool = false) async throws -> Int {
        var request = URLRequest(url: try #require(URL(string: "https://\(host)")))
        if body > 0 {
            request.httpMethod = "POST"
            request.httpBody = Data(count: body)
        }
        if let wish {
            let key = UUID().uuidString
            wishes.withLock { $0[key] = wish }
            request.setValue(key, forHTTPHeaderField: "X-Wish")
        }
        let (data, _) = try await isPart ? transport.partData(for: request) : transport.data(for: request)
        return try #require(Int(String(decoding: data, as: UTF8.self)))
    }

    @discardableResult
    func sendForLargeRow() async throws -> Int {
        let (data, _, _) = try await transport.timedData(for: URLRequest(url: Self.url), forLargeRow: true)
        return try #require(Int(String(decoding: data, as: UTF8.self)))
    }

    func expectTimeOut(_ wish: Meets? = nil, body: Int = 0, isPart: Bool = false) async {
        do {
            _ = try await send(wish, body: body, isPart: isPart)
            Issue.record("answered")
        } catch { #expect((error as? URLError)?.code == .timedOut) }
    }

    func held(_ name: String) async {
        try? await eventually("\(name) is under way") { lock.withLock { waiting[name] != nil } }
    }

    func release(_ name: String, _ meets: Meets) {
        guard let stub = lock.withLock({ waiting.removeValue(forKey: name) }) else {
            Issue.record("\(name) is not under way")
            return
        }
        stub.later { stub.meet(meets) }
    }

    fileprivate func start(_ stub: Stub) {
        let session = stub.request.value(forHTTPHeaderField: "X-Session").flatMap(Int.init) ?? 0
        let wish = stub.request.value(forHTTPHeaderField: "X-Wish").flatMap { key in wishes.withLock { $0[key] } }
        let meets = wish ?? answers(session)
        if case .hold(let name) = meets { lock.withLock { waiting[name] = stub } } else { stub.meet(meets) }
    }
}

private final class Stub: URLProtocol, @unchecked Sendable {
    private var loop: CFRunLoop?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        loop = CFRunLoopGetCurrent()
        guard let link = Link.known(request.value(forHTTPHeaderField: "X-Link") ?? "") else { return meet(.fail(.badURL)) }
        link.start(self)
    }

    override func stopLoading() {}

    /// On the thread URLSession called `startLoading` on, as it asks.
    func later(_ work: @escaping @Sendable () -> Void) {
        CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue, work)
        CFRunLoopWakeUp(loop)
    }

    func meet(_ meets: Link.Meets) {
        switch meets {
        case .answer:
            respond()
            client?.urlProtocol(self, didLoad: body())
            client?.urlProtocolDidFinishLoading(self)
        case .timeOutInside:
            respond()
            // URLSession holds back a head with no body behind it.
            client?.urlProtocol(self, didLoad: Data(repeating: 7, count: 4096))
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
        case .timeOut: client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
        case .fail(let code): client?.urlProtocol(self, didFailWithError: URLError(code))
        case .hold: break
        }
    }

    private func respond() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    }

    /// The session's number, or as many records as a page asks for.
    private func body() -> Data {
        let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
        guard let limit = items?.first(where: { $0.name == "limit" })?.value.flatMap(Int.init) else {
            return Data((request.value(forHTTPHeaderField: "X-Session") ?? "").utf8)
        }
        let records = (0..<limit).map { #"{"pos":\#($0 + 1),"id":"AAAA","blob":"AAAA"}"# }
        return Data(#"{"records":[\#(records.joined(separator: ","))],"head":\#(limit),"floor":0}"#.utf8)
    }
}
