import BrowserCore
import Foundation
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
        for name in names { link.release(name, .timeOut) }
        for task in tasks { await #expect(throws: URLError.self) { try await task.value } }
        // Past the limit, so only the retired session itself explains one renewal.
        link.advance(FixedChoices.messagesSessionRenewalInterval)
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
        #expect(try await page().records.count == 25)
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
    static let all = Mutex<[String: Link]>([:])

    let id = UUID().uuidString
    let answers: @Sendable (Int) -> Meets
    let transport: URLSessionTransport
    private let made: Counter
    private let clock: Clock
    private let wishes = Mutex<[String: Meets]>([:])
    private let lock = NSLock()
    private nonisolated(unsafe) var waiting: [String: Stub] = [:]

    private final class Counter: Sendable { let value = Mutex(0) }
    private final class Clock: Sendable { let value = Mutex(ContinuousClock.now) }

    init(answers: @escaping @Sendable (Int) -> Meets) {
        self.answers = answers
        let made = Counter(), clock = Clock(), id = id
        self.made = made
        self.clock = clock
        transport = URLSessionTransport(
            protocolClasses: [Stub.self],
            eachRequestSession: { configuration in
                let number = made.value.withLock { (n: inout Int) -> Int in n += 1; return n }
                configuration.httpAdditionalHeaders = ["X-Link": id, "X-Session": String(number)]
            },
            // Each look is a little later, so no two events share a moment.
            now: { clock.value.withLock { (t: inout ContinuousClock.Instant) -> ContinuousClock.Instant in t += .microseconds(1); return t } }
        )
        Self.all.withLock { $0[id] = self }
    }

    var sessions: Int { made.value.withLock { $0 } }
    func advance(_ time: Duration) { clock.value.withLock { $0 += time } }

    /// The number of the session that was answered.
    @discardableResult
    func send(_ wish: Meets? = nil) async throws -> Int {
        var request = URLRequest(url: Self.url)
        if let wish {
            let key = UUID().uuidString
            wishes.withLock { $0[key] = wish }
            request.setValue(key, forHTTPHeaderField: "X-Wish")
        }
        let (data, _) = try await transport.data(for: request)
        return try #require(Int(String(decoding: data, as: UTF8.self)))
    }

    func expectTimeOut(_ wish: Meets? = nil) async {
        do {
            _ = try await send(wish)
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
        let link = Link.all.withLock { $0[request.value(forHTTPHeaderField: "X-Link") ?? ""] }
        guard let link else { return meet(.fail(.badURL)) }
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
