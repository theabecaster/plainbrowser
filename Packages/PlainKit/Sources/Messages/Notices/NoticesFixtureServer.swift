import BrowserCore
import Foundation

/// The four Notices routes of docs/messages-api.md §12b, answered in memory as the server does:
/// revisions, acknowledgments that start the appeal window, one appeal per decision, the 409s,
/// the rate limit and a server without Notices (`404`). The app's tests drive the client through
/// it, and `-PlainNotices <scenario>` puts it behind a fixtures run (captures, UI tests).
///
/// It mirrors the contract, not the Go code: the server lane's own tests hold that.
public actor NoticesFixtureServer: NoticesTransport {
    /// What a scripted route answers instead of its usual answer.
    public enum Failure: Sendable, Equatable {
        case offline, server, limited(seconds: Int)
        /// One route's 404 while the others answer (Notices turned off and on between two calls).
        case notFound
        /// Answers as usual: queued before a failure meant for a later call of the route.
        case pass
        /// The server does the work, and the answer never arrives (a dropped connection, a quit).
        case lost
    }

    struct Entry: Sendable {
        var notice: ModerationNotice
        var seenRev = 0
        var shownAt: Date?
        var toastRev = 0
        /// Another phone's acknowledgment counted `seenRev`: this one never claims its toast.
        var seenElsewhere = false
        var silent = false
        var retracted = false
    }

    public nonisolated let apiBaseURL = URL(string: "https://api.fixtures.plainbrowser.invalid")!
    public nonisolated let clientHeader = "ios/0/1"

    private var entries: [Entry] = []
    private let now: @Sendable () -> Date
    /// The routes answer `404 not_found` (an old server, or `PLAIN_MOD_NOTICES=off`).
    public var routesOff = false
    /// Answers queued per route ("list", "seen", "appeal", "one"), used once each, in order.
    private var failures: [String: [Failure]] = [:]
    /// Each call waits this long first (a slow network, for the sending state's captures).
    public var delay: Duration = .zero
    /// The operator answers an appeal at the next read of the list after it: upheld with this
    /// note, or reversed (a comment restored), with this note.
    private var answerNext: (reverse: Bool, note: String?)?
    /// With `afterLeaving`, the answer waits for Plain to leave the front first (`leftTheFront`):
    /// "at the next open", whatever the screen still reads before then.
    private var answerArmed = true
    /// The operator removes the hidden comment under the next appeal, so it meets `409 changed`.
    private var removeOnAppeal: Int?
    /// Requests seen, by route, for the tests.
    public private(set) var calls: [String] = []
    /// Requests that arrived, by route, before their delay: one under way shows here first.
    public private(set) var arrived: [String] = []

    /// Where a held request waits: arrived (the server has not looked at it yet), or answered
    /// (the server did the work and its answer has not left).
    public enum Stage: Sendable, Hashable { case arrived, answered }

    /// A request waiting at the server, until a test releases it by its handle.
    public struct HeldRequest: Sendable, Equatable {
        /// The request's place in the order requests arrived.
        public let id: Int
        /// "list", "seen", "one" or "appeal".
        public let route: String
        /// A list request with a cursor (a later page).
        public let later: Bool
        public let stage: Stage
    }

    /// The stages each route's requests wait at, until released one by one.
    private var holds: [String: Set<Stage>] = [:]
    private var waiting: [(request: HeldRequest, continuation: CheckedContinuation<Void, Never>)] = []
    /// Each route's requests wait at these stages from now on (empty: none). Read as each request
    /// reaches a stage, so a change applies to requests already on their way.
    public func hold(_ route: String, at stages: Set<Stage>) { holds[route] = stages.isEmpty ? nil : stages }
    /// Every request waiting, in the order they began to wait.
    public var heldRequests: [HeldRequest] { waiting.map(\.request) }
    /// Lets one waiting request go on (to its next stage, or to the app).
    public func release(_ id: Int) {
        guard let index = waiting.firstIndex(where: { $0.request.id == id }) else { return }
        waiting.remove(at: index).continuation.resume()
    }
    private func wait(_ request: HeldRequest) async {
        await withCheckedContinuation { waiting.append((request, $0)) }
    }
    private func toggle(_ route: String, _ stage: Stage, _ held: Bool) {
        var stages = holds[route] ?? []
        if held { stages.insert(stage) } else { stages.remove(stage) }
        hold(route, at: stages)
    }

    /// With `holdSeen`, each acknowledgment waits here, arrived and unanswered, until released.
    public func holdSeen(_ held: Bool) { toggle("seen", .arrived, held) }
    /// With `holdSeenAnswers`, each acknowledgment is answered as the server stands when it
    /// arrives, and that answer waits (with `holdSeen`'s, released by `releaseSeen`).
    public func holdSeenAnswers(_ held: Bool) { toggle("seen", .answered, held) }
    /// The same for a single entry's read (`one`).
    public func holdOneAnswers(_ held: Bool) { toggle("one", .answered, held) }
    public var seenWaitingCount: Int { waiting.count }
    /// Lets every waiting request go on.
    public func releaseSeen() {
        let all = waiting
        waiting = []
        for item in all { item.continuation.resume() }
    }
    /// Stops holding list reads and lets every waiting list request go on.
    public func releaseHeldReads() {
        hold("list", at: [])
        let released = waiting.filter { $0.request.route == "list" }
        waiting.removeAll { $0.request.route == "list" }
        for item in released { item.continuation.resume() }
    }
    /// Every acknowledgment, as sent.
    public private(set) var acknowledged: [ModerationNotice.Key] = []
    /// Entries an acknowledgment of this phone counted seen at a revision that deserved a toast:
    /// the toasts this phone owes the person.
    public private(set) var toastsOwed: [ModerationNotice.Key] = []
    /// Entries whose appeal the server took.
    public private(set) var appealed: Set<String> = []
    /// Entries a page holds at most (the contract's 50; tests may page smaller).
    public private(set) var pageSize = 50
    public func setPageSize(_ size: Int) { pageSize = max(1, size) }

    /// One answer that reached the app: what it said, for checking the app against it.
    public struct Exchange: Sendable {
        /// The request's place in the order requests arrived.
        public let id: Int
        public let route: String
        /// A list request with a cursor (a later page).
        public let later: Bool
        public let status: Int
        /// The entries asked about (an acknowledgment's keys, one entry's id, an appeal's id).
        public let asked: [String]
        /// The entries the answer holds, at their revisions.
        public let present: [ModerationNotice.Key]
        /// A list answer that ends the list (no `next`).
        public let complete: Bool
        /// Of the entries the answer holds: those it says are seen, those with an appeal, and
        /// those whose appeal window started (the facts a same revision only adds to).
        public var seen: Set<String> = []
        public var appealed: Set<String> = []
        public var windowed: Set<String> = []
    }
    /// Every answer that reached the app, in the order it left.
    public private(set) var exchanges: [Exchange] = []
    /// Requests under way (arrived, not answered yet), held ones included.
    public private(set) var underWay = 0

    /// Whether the entry stands: listed (not retracted, not silent).
    public func stands(_ id: String) -> Bool { entries.contains { $0.notice.id == id && !$0.silent && !$0.retracted } }

    public init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    // MARK: Setting it up

    /// Adds an entry as the server holds it. `seen` marks it acknowledged at its revision (and
    /// shown, so its window runs); `toast` that this revision deserves a toast.
    public func add(_ notice: ModerationNotice, seen: Bool = false, toast: Bool = false, silent: Bool = false) {
        var entry = Entry(notice: notice)
        entry.seenRev = seen ? notice.rev : 0
        entry.shownAt = seen ? notice.changedAt : nil
        entry.toastRev = toast ? notice.rev : 0
        entry.silent = silent
        entries.append(entry)
    }

    /// Another phone of the account acknowledges the entry at its revision first: this phone's
    /// acknowledgment no longer claims its toast.
    public func seenOnAnotherPhone(_ id: String) {
        guard let index = entries.firstIndex(where: { $0.notice.id == id }) else { return }
        entries[index].seenRev = entries[index].notice.rev
        entries[index].seenElsewhere = true
        if entries[index].shownAt == nil { entries[index].shownAt = now() }
    }

    public func fail(_ route: String, with failure: Failure) {
        failures[route, default: []].append(failure)
    }
    /// Failures still queued for `route`.
    public func failuresLeft(_ route: String) -> Int { failures[route]?.count ?? 0 }

    public func setRoutesOff(_ off: Bool) { routesOff = off }
    public func setDelay(_ value: Duration) { delay = value }

    /// The operator answers the next appeal at the next read of the list.
    public func answerNextAppeal(reverse: Bool = false, note: String? = nil, afterLeaving: Bool = false) {
        answerNext = (reverse, note)
        answerArmed = !afterLeaving
    }

    /// Plain left the front (the app's background notification, fixtures runs only).
    public func leftTheFront() { answerArmed = true }

    /// The next appeal finds its hidden comment removed under `rule` (a draft written against a hold).
    public func removeOnNextAppeal(rule: Int) { removeOnAppeal = rule }

    /// The operator acts on an entry: its new state, with a new revision (and a toast when
    /// `toast`). A new decision (a hold becoming a removal) clears its shown time.
    public func operatorChanges(_ id: String, toast: Bool = true, _ change: @Sendable (inout ModerationNotice) -> Void) {
        guard let index = entries.firstIndex(where: { $0.notice.id == id }) else { return }
        let phase = entries[index].notice.phase
        change(&entries[index].notice)
        entries[index].notice.rev += 1
        entries[index].notice.changedAt = now()
        if entries[index].notice.phase != phase {
            entries[index].shownAt = nil
            entries[index].notice.appeal = nil
        }
        if toast { entries[index].toastRev = entries[index].notice.rev }
    }

    /// `--mistake`: the entry is retracted, never listed again.
    public func retract(_ id: String) {
        guard let index = entries.firstIndex(where: { $0.notice.id == id }) else { return }
        entries[index].retracted = true
    }

    public func entry(_ id: String) -> ModerationNotice? {
        entries.first { $0.notice.id == id }.map(present)
    }

    // MARK: NoticesTransport

    public func accountData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let path = request.url?.path ?? ""
        arrived.append(path.hasSuffix("/notices/seen") ? "seen" : path.hasSuffix("/notices") ? "list" : "other")
        let route: String
        if path.hasSuffix("/notices") { route = "list" } else if path.hasSuffix("/notices/seen") { route = "seen" } else if path.hasSuffix("/appeal") {
            route = "appeal"
        } else {
            route = "one"
        }
        let later = route == "list" && request.url?.query?.contains("before") == true
        let number = arrived.count
        underWay += 1
        defer { underWay -= 1 }
        if holds[route]?.contains(.arrived) == true { await wait(HeldRequest(id: number, route: route, later: later, stage: .arrived)) }
        if delay > .zero { try? await Task.sleep(for: delay) }
        calls.append(route)
        if routesOff { return answer(404, ["error": "not_found", "message": "Notices are off"], request) }
        var lost = false
        if var queue = failures[route], !queue.isEmpty {
            let failure = queue.removeFirst()
            failures[route] = queue
            switch failure {
            case .pass: break
            case .lost: lost = true
            case .offline: throw URLError(.notConnectedToInternet)
            case .server: return answer(500, ["error": "internal", "message": "fixture"], request)
            case .notFound: return answer(404, ["error": "not_found", "message": "fixture"], request)
            case .limited(let seconds):
                return answer(429, ["error": "rate_limited", "message": "fixture", "retry_after_s": seconds], request)
            }
        }
        let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        let answer: (Data, HTTPURLResponse)
        switch route {
        case "list": answer = list(request)
        case "seen": answer = seen(body, request)
        case "appeal": answer = appeal(path, body, request)
        default: answer = one(path, request)
        }
        if holds[route]?.contains(.answered) == true { await wait(HeldRequest(id: number, route: route, later: later, stage: .answered)) }
        if lost { throw URLError(.networkConnectionLost) }
        exchanges.append(exchange(number, route, later, path, answer, body))
        return answer
    }

    /// What an answer says, as the app will read it.
    private func exchange(
        _ number: Int, _ route: String, _ later: Bool, _ path: String, _ answer: (Data, HTTPURLResponse), _ body: [String: Any]
    ) -> Exchange {
        let json = (try? JSONSerialization.jsonObject(with: answer.0) as? [String: Any]) ?? [:]
        var items = (json["notices"] as? [[String: Any]]) ?? []
        if let one = json["notice"] as? [String: Any] { items.append(one) }
        let present = items.compactMap { item -> ModerationNotice.Key? in
            guard let id = item["id"] as? String, let rev = item["rev"] as? Int else { return nil }
            return ModerationNotice.Key(id: id, rev: rev)
        }
        let asked: [String]
        switch route {
        case "seen": asked = ((body["seen"] as? [[String: Any]]) ?? []).compactMap { $0["id"] as? String }
        case "one": asked = [(path as NSString).lastPathComponent]
        case "appeal": asked = [((path as NSString).deletingLastPathComponent as NSString).lastPathComponent]
        default: asked = []
        }
        func ids(_ holds: ([String: Any]) -> Bool) -> Set<String> {
            Set(items.filter(holds).compactMap { $0["id"] as? String })
        }
        var exchange = Exchange(id: number, route: route, later: later, status: answer.1.statusCode, asked: asked, present: present,
                                complete: route == "list" && answer.1.statusCode == 200 && json["next"] is NSNull)
        exchange.seen = ids { $0["seen"] as? Bool == true }
        exchange.appealed = ids { $0["appeal"] is [String: Any] }
        exchange.windowed = ids { $0["appeal_until"] is NSNumber }
        return exchange
    }

    // MARK: Routes

    private func list(_ request: URLRequest) -> (Data, HTTPURLResponse) {
        if let pending = answerNext, answerArmed, let index = entries.firstIndex(where: { $0.notice.appeal?.state == .waiting }) {
            answerNext = nil
            let at = now()
            if pending.reverse {
                operatorChanges(entries[index].notice.id) {
                    $0.state = .reversed
                    $0.restored = true
                    $0.appeal?.state = .reversed
                    $0.appeal?.answeredAt = at
                    $0.appeal?.answer = nil
                    $0.appeal?.note = pending.note
                }
            } else {
                operatorChanges(entries[index].notice.id) {
                    $0.appeal?.state = .upheld
                    $0.appeal?.answeredAt = at
                    $0.appeal?.answer = .kept
                    $0.appeal?.note = pending.note
                }
            }
        }
        let shown = entries.filter { !$0.silent && !$0.retracted }.map(present)
        // The contract's order: the standing ban, waiting appeals, unseen, the rest; newest first.
        func group(_ n: ModerationNotice) -> Int {
            if n.kind == .ban, n.state == .active { return 0 }
            if n.appeal?.state == .waiting { return 1 }
            if !n.seen { return 2 }
            return 3
        }
        let ordered = shown.sorted { group($0) != group($1) ? group($0) < group($1) : $0.changedAt > $1.changedAt }
        let start = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?
            .first { $0.name == "before" }?.value.flatMap(Int.init) ?? 0
        let page = Array(ordered.dropFirst(start).prefix(pageSize))
        let next = start + page.count < ordered.count ? String(start + page.count) : nil
        var body: [String: Any] = ["notices": page.map(json), "unseen": shown.count(where: { !$0.seen })]
        body["next"] = next ?? NSNull()
        return answer(200, body, request)
    }

    private func one(_ path: String, _ request: URLRequest) -> (Data, HTTPURLResponse) {
        let id = (path as NSString).lastPathComponent
        guard let entry = entries.first(where: { $0.notice.id == id && !$0.silent && !$0.retracted }) else {
            return answer(404, ["error": "not_found", "message": "fixture"], request)
        }
        return answer(200, ["notice": json(present(entry))], request)
    }

    private func seen(_ body: [String: Any], _ request: URLRequest) -> (Data, HTTPURLResponse) {
        let items = (body["seen"] as? [[String: Any]]) ?? []
        guard (1...FixedChoices.noticesSeenBatch).contains(items.count) else {
            return answer(400, ["error": "bad_request", "message": "1 to 50"], request)
        }
        let keys = items.compactMap { item -> ModerationNotice.Key? in
            guard let id = item["id"] as? String, let rev = item["rev"] as? Int else { return nil }
            return ModerationNotice.Key(id: id, rev: rev)
        }
        // A revision above the entry's refuses the whole call.
        for key in keys {
            if let entry = entries.first(where: { $0.notice.id == key.id }), key.rev > entry.notice.rev {
                return answer(400, ["error": "bad_request", "message": "future revision"], request)
            }
        }
        var out: [[String: Any]] = []
        for key in keys {
            acknowledged.append(key)
            guard let index = entries.firstIndex(where: { $0.notice.id == key.id && !$0.silent && !$0.retracted }) else { continue }
            if key.rev == entries[index].notice.rev {
                if entries[index].seenRev < key.rev {
                    entries[index].seenElsewhere = false
                    if entries[index].toastRev == key.rev, NoticeRules.toastKind(entries[index].notice) != nil { toastsOwed.append(key) }
                }
                entries[index].seenRev = max(entries[index].seenRev, key.rev)
                if entries[index].shownAt == nil { entries[index].shownAt = now() }
            }
            out.append(json(present(entries[index])))
        }
        return answer(200, ["notices": out], request)
    }

    private func appeal(_ path: String, _ body: [String: Any], _ request: URLRequest) -> (Data, HTTPURLResponse) {
        let id = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
        guard let index = entries.firstIndex(where: { $0.notice.id == id && !$0.silent && !$0.retracted }) else {
            return answer(404, ["error": "not_found", "message": "fixture"], request)
        }
        guard let text = body["text"] as? String, let phase = body["phase"] as? String, let rev = body["rev"] as? Int,
              NoticeRules.appealFit(text) == .fits
        else {
            return answer(400, ["error": "bad_request", "message": "text"], request)
        }
        if let rule = removeOnAppeal, entries[index].notice.phase == .hidden {
            removeOnAppeal = nil
            operatorChanges(entries[index].notice.id) {
                $0.phase = .removed
                $0.rule = rule
                $0.auto = false
            }
        }
        let current = present(entries[index])
        if phase != current.appealPhase || rev != current.rev {
            return answer(409, ["error": "changed", "message": "fixture", "notice": json(current)], request)
        }
        if current.appeal != nil {
            return answer(409, ["error": "appeal_exists", "message": "fixture", "notice": json(current)], request)
        }
        guard current.canAppeal else {
            return answer(409, ["error": "appeal_closed", "message": "fixture", "notice": json(current)], request)
        }
        guard current.current else {
            return answer(409, ["error": "moved", "message": "fixture", "notice": json(current)], request)
        }
        entries[index].notice.appeal = ModerationNotice.Appeal(state: .waiting, at: now())
        appealed.insert(id)
        return answer(200, ["notice": json(present(entries[index]))], request)
    }

    // MARK: Pieces

    /// The entry as the server presents it: seen, toast, the window and whether it can be appealed.
    private func present(_ entry: Entry) -> ModerationNotice {
        var notice = entry.notice
        notice.seen = entry.seenRev >= notice.rev
        notice.toast = entry.toastRev == notice.rev && entry.seenRev < notice.rev
        notice.claimed = notice.seen && !entry.seenElsewhere
        if notice.kind == .report {
            notice.current = true
        } else if !notice.current {
            notice.toast = false
            notice.claimed = false
        }
        notice.appealUntil = entry.shownAt.map { $0.addingTimeInterval(90 * 86_400) }
        let open = notice.appealUntil.map { now() < $0 } ?? false
        notice.canAppeal = notice.state == .active && notice.kind != .report && notice.appeal == nil && open
        if notice.phase != .hidden || notice.state != .active { notice.auto = false }
        return notice
    }

    private func json(_ notice: ModerationNotice) -> [String: Any] {
        let data = (try? JSONEncoder().encode(NoticesWire.wire(notice))) ?? Data()
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    private func answer(_ status: Int, _ body: [String: Any], _ request: URLRequest) -> (Data, HTTPURLResponse) {
        let data = (try? JSONSerialization.data(withJSONObject: body)) ?? Data()
        var headers = ["Content-Type": "application/json", "Cache-Control": "no-store"]
        if status == 429, let seconds = body["retry_after_s"] as? Int { headers["Retry-After"] = String(seconds) }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/2", headerFields: headers)!
        return (data, response)
    }
}
