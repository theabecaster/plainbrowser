import Foundation
@testable import Messages
import MessagesCore

/// A scripted server (plan §8 "Tests": "Failure tests with the scripted seams"): the endpoints
/// the engine uses, in memory. It routes sealed envelopes to device queues and never opens
/// them. A test can drop requests, lose answers, close streams and replay rows.
actor FakeServer: MessagesTransport {
    struct Account {
        var id: ID16
        var handle: String?
        var list: [String: Any]?
        var devices: [ID16: [[String: Any]]] = [:]
    }

    struct Conversation {
        var commit: [String: Any]
        var members: [ID16]
        var seq: UInt64 = 1
    }

    private var accounts: [String: Account] = [:]
    private var byID: [ID16: String] = [:]
    private var sessions: [String: (name: String, device: ID16?)] = [:]
    private var conversations: [ID16: Conversation] = [:]
    private var queues: [ID16: [[String: Any]]] = [:]
    private var heads: [ID16: UInt64] = [:]
    private var streams: [ID16: [UUID: AsyncThrowingStream<Data, any Error>.Continuation]] = [:]
    private var dedup: [String: [String: Any]] = [:]
    /// Each account's own profile blob and its revision (api §4A), by account name.
    private(set) var profiles: [String: (revision: UInt64, blob: Data)] = [:]
    /// Each account's settings record (api §4B) and history log (api §4C), by account name.
    private(set) var settings: [String: (revision: UInt64, blob: Data)] = [:]
    private(set) var history: [String: [(pos: UInt64, id: Data, blob: Data)]] = [:]
    private var historyHeads: [String: UInt64] = [:]
    private var forgotten: [String: Set<Data>] = [:]
    private var settingsHistory: [String: [Data]] = [:]

    /// Serves the account's previous settings blob again under a newer revision (a rollback).
    func rollBackSettings(_ name: String) {
        guard let old = settingsHistory[name]?.last, let current = settings[name] else { return }
        settings[name] = (current.revision + 1, old)
    }

    // Scripting.
    /// Requests whose path contains the key fail in transport, this many times.
    var failures: [String: Int] = [:]
    /// Requests whose path contains the key are applied, then their answer is lost.
    var lostAnswers: [String: Int] = [:]
    /// Requests whose method and path contain the key answer this status with this error code, this many times.
    var refusals: [String: (count: Int, status: Int, code: String)] = [:]
    private(set) var requests: [String] = []
    private(set) var streamConnects = 0
    private(set) var acceptedBundles = 0
    private(set) var duplicateBundles = 0
    /// Every sealed envelope's bytes, to show no plaintext leaves a device.
    private(set) var ciphertexts: [Data] = []
    var nowMs: @Sendable () -> UInt64 = { UInt64(Date().timeIntervalSince1970 * 1000) }

    func fail(_ path: String, times: Int) { failures[path] = times }
    func loseAnswer(_ path: String, times: Int) { lostAnswers[path] = times }
    func refuse(_ path: String, times: Int, status: Int, code: String) { refusals[path] = (times, status, code) }
    func count(_ path: String) -> Int { requests.filter { $0.contains(path) }.count }

    /// Closes every open stream as a dropped connection.
    func dropStreams() {
        for (_, list) in streams { for c in list.values { c.finish(throwing: URLError(.networkConnectionLost)) } }
        streams = [:]
    }

    /// Ends every open stream with an event (`rollover`, `revoked`, `replaced`).
    func endStreams(with event: String, data: String = "{}") {
        for (_, list) in streams {
            for c in list.values {
                c.yield(Data("event: \(event)\ndata: \(data)\n\n".utf8))
                c.finish()
            }
        }
        streams = [:]
    }

    /// Queues a device's last envelope row again under a new queue number (a duplicate delivery).
    func replayLastEnvelope(to account: String) {
        guard let a = accounts[account], let device = a.devices.keys.first,
              let row = (allRows[device] ?? []).last(where: { $0["kind"] as? String == "envelope" })
        else { return }
        enqueue(row, to: device)
    }

    private var allRows: [ID16: [[String: Any]]] = [:]

    /// A never-stored event to the open streams of these devices (api §6 "Event stream").
    private func publish(_ name: String, _ data: [String: Any], to devices: some Sequence<ID16>) {
        for d in devices { for c in streams[d, default: [:]].values { c.yield(event(name, data, id: nil)) } }
    }

    /// The account's devices other than the caller's.
    private func otherDevices(of name: String, except device: ID16?) -> [ID16] {
        (accounts[name]?.devices.keys).map { Array($0) }?.filter { $0 != device } ?? []
    }

    /// A new list of an account: its `device_list` row to its own other devices and to every
    /// device that shares a conversation with it (protocol §5 "Publishing").
    private func announceList(of name: String, except device: ID16) {
        guard let a = accounts[name], let list = a.list else { return }
        var audience = Set(a.devices.keys)
        for c in conversations.values where c.members.contains(a.id) {
            for m in c.members { if let n = byID[m], let other = accounts[n] { audience.formUnion(other.devices.keys) } }
        }
        audience.remove(device)
        for d in audience.sorted() {
            enqueue(["kind": "device_list", "at": nowMs(), "account_id": a.id.uuidString, "list": list], to: d)
        }
    }

    /// The history log's size, for tests.
    func historyCount(_ name: String) -> Int { history[name]?.count ?? 0 }

    /// Empties an account's log (as if its messages came before the log existed).
    func dropHistory(_ name: String) {
        history[name] = []
        forgotten[name] = []
    }

    // MARK: Transport

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let path = request.url?.path ?? ""
        let method = request.httpMethod ?? "GET"
        requests.append("\(method) \(path)")
        for (key, left) in failures where left > 0 && path.contains(key) {
            failures[key] = left - 1
            throw URLError(.notConnectedToInternet)
        }
        // A refusal's key may name the method too ("PUT /v1/…").
        for (key, r) in refusals where r.count > 0 && "\(method) \(path)".contains(key) {
            refusals[key] = (r.count - 1, r.status, r.code)
            return respond(request, r.status, ["error": r.code, "message": r.code])
        }
        let (status, body) = handle(method, path, request)
        for (key, left) in lostAnswers where left > 0 && path.contains(key) {
            lostAnswers[key] = left - 1
            throw URLError(.timedOut)
        }
        return respond(request, status, body)
    }

    private func respond(_ request: URLRequest, _ status: Int, _ body: Any?) -> (Data, HTTPURLResponse) {
        let data = body.flatMap { try? JSONSerialization.data(withJSONObject: $0) } ?? Data()
        return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!)
    }

    func stream(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>) {
        let path = request.url?.path ?? ""
        requests.append("STREAM \(path)")
        for (key, left) in failures where left > 0 && path.contains(key) {
            failures[key] = left - 1
            throw URLError(.notConnectedToInternet)
        }
        guard let session = session(request), let device = session.device else {
            let (data, response) = respond(request, 401, ["error": "session_invalid", "message": ""])
            return (response, AsyncThrowingStream { $0.yield(data); $0.finish() })
        }
        streamConnects += 1
        let after = UInt64(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "after" }?.value ?? "0") ?? 0
        let (stream, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
        let key = UUID()
        streams[device, default: [:]][key] = continuation
        let meta: [String: Any] = ["head": heads[device] ?? 0, "expired_through": 0, "retired_prekeys": [], "generation": streamConnects]
        continuation.yield(event("meta", meta, id: nil))
        for row in queues[device] ?? [] where (row["q"] as? UInt64 ?? 0) > after {
            continuation.yield(event("row", row, id: row["q"] as? UInt64))
        }
        return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!, stream)
    }

    private func event(_ name: String, _ data: [String: Any], id: UInt64?) -> Data {
        let json = String(decoding: (try? JSONSerialization.data(withJSONObject: data)) ?? Data(), as: UTF8.self)
        return Data(("event: \(name)\n" + (id.map { "id: \($0)\n" } ?? "") + "data: \(json)\n\n").utf8)
    }

    // MARK: Routes

    private func session(_ request: URLRequest) -> (name: String, device: ID16?)? {
        guard let header = request.value(forHTTPHeaderField: "Authorization"), header.hasPrefix("Bearer ") else { return nil }
        return sessions[String(header.dropFirst(7))]
    }

    private func enqueue(_ row: [String: Any], to device: ID16) {
        let q = (heads[device] ?? 0) + 1
        heads[device] = q
        var row = row
        row["q"] = q
        queues[device, default: []].append(row)
        allRows[device, default: []].append(row)
        for c in streams[device, default: [:]].values { c.yield(event("row", row, id: q)) }
    }

    private func accountJSON(_ a: Account) -> [String: Any] {
        [
            "id": a.id.uuidString, "handle": a.handle as Any? ?? NSNull(), "member_number": 1, "created_at": 1_796_378_400_000,
            "state": a.handle == nil ? "pending_handle" : "active",
        ]
    }

    private func handle(_ method: String, _ path: String, _ request: URLRequest) -> (Int, Any?) {
        let body = (request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
        let parts = path.split(separator: "/").map(String.init)  // ["v1", ...]
        func error(_ status: Int, _ code: String) -> (Int, Any?) { (status, ["error": code, "message": code]) }

        if method == "POST", path == "/v1/auth/dev" {
            guard let name = body["name"] as? String else { return error(400, "bad_request") }
            let created = accounts[name] == nil
            if created {
                let id = ID16.random()
                accounts[name] = Account(id: id)
                byID[id] = name
            }
            let token = Base64URL.encode(Crypto.random32())
            sessions[token] = (name, nil)
            return (created ? 201 : 200, [
                "session_token": token, "session_expires_at": 1_896_464_800_000, "created": created, "account": accountJSON(accounts[name]!),
            ])
        }
        guard let auth = request.value(forHTTPHeaderField: "Authorization").map({ String($0.dropFirst(7)) }), let session = sessions[auth],
              var me = accounts[session.name]
        else { return error(401, "session_invalid") }

        switch (method, parts.count >= 2 ? parts[1] : "") {
        case ("PUT", "account") where path == "/v1/account/handle":
            me.handle = body["handle"] as? String
            accounts[session.name] = me
            return (200, ["account": accountJSON(me)])
        case ("POST", "account") where path == "/v1/account/identity":
            guard let device = (body["device_id"] as? String).flatMap(ID16.init(uuidString:)) else { return error(400, "malformed") }
            me.list = body["list"] as? [String: Any]
            me.devices[device] = body["prekeys"] as? [[String: Any]] ?? []
            accounts[session.name] = me
            sessions[auth] = (session.name, device)
            return (200, ["version": 1])
        case ("POST", "devices") where path == "/v1/devices", ("POST", "account") where path == "/v1/account/identity/replace":
            // A new device under the account (or a replaced key): the list as sent, bound.
            guard let device = (body["device_id"] as? String).flatMap(ID16.init(uuidString:)) else { return error(400, "malformed") }
            if session.device == device { return (200, ["version": 2]) }
            me.list = body["list"] as? [String: Any]
            if path.hasSuffix("replace") { me.devices = [:] }
            // Devices the new list leaves out are gone (a returning phone drops its old entry).
            if let l = me.list, let dl = (l["dl"] as? String).flatMap(Base64URL.decode), let parsed = try? DeviceList(parsing: dl) {
                let kept = Set(parsed.devices.map(\.deviceID))
                for d in me.devices.keys where !kept.contains(d) { me.devices[d] = nil }
            }
            me.devices[device] = body["prekeys"] as? [[String: Any]] ?? []
            accounts[session.name] = me
            sessions[auth] = (session.name, device)
            // Every conversation of the account starts on the new device with its head commit
            // (api §4 "Enrollment side effects"); everyone who shares one hears of the device.
            for (id, c) in conversations.sorted(by: { $0.key < $1.key }) where c.members.contains(me.id) {
                enqueue(["kind": "commit", "seq": 1, "at": nowMs(), "conversation_id": id.uuidString, "commit": c.commit["commit"]!, "sig": c.commit["sig"]!], to: device)
            }
            announceList(of: session.name, except: device)
            return (200, ["version": 2])
        case ("GET", "account") where path == "/v1/account/settings":
            guard session.device != nil else { return error(403, "device_required") }
            guard let p = settings[session.name] else { return (200, ["revision": 0, "blob": NSNull()]) }
            return (200, ["revision": p.revision, "blob": Base64URL.encode(p.blob)])
        case ("PUT", "account") where path == "/v1/account/settings":
            guard session.device != nil, let base = (body["base"] as? NSNumber)?.uint64Value,
                  let blob = (body["blob"] as? String).flatMap(Base64URL.decode), blob.count >= 45, blob.count <= 65_536, blob.first == 1
            else { return error(400, "malformed") }
            let current = settings[session.name]?.revision ?? 0
            guard base == current else {
                if base + 1 == current, settings[session.name]?.blob == blob { return (200, ["revision": current]) }
                return (409, ["error": "revision_conflict", "message": "", "revision": current])
            }
            if let old = settings[session.name] { settingsHistory[session.name, default: []].append(old.blob) }
            settings[session.name] = (current + 1, blob)
            publish("settings", ["revision": current + 1], to: otherDevices(of: session.name, except: session.device))
            return (200, ["revision": current + 1])
        case ("POST", "history") where path == "/v1/history/records":
            guard session.device != nil, let list = body["records"] as? [[String: Any]], !list.isEmpty, list.count <= 100 else {
                return error(400, "malformed")
            }
            var head = historyHeads[session.name] ?? 0
            var stored = 0
            for r in list {
                guard let id = (r["id"] as? String).flatMap(Base64URL.decode), id.count == 16,
                      let blob = (r["blob"] as? String).flatMap(Base64URL.decode), blob.count >= 45, blob.first == 1
                else { return error(400, "malformed") }
                guard forgotten[session.name]?.contains(id) != true, history[session.name]?.contains(where: { $0.id == id }) != true else { continue }
                head += 1
                history[session.name, default: []].append((head, id, blob))
                stored += 1
            }
            historyHeads[session.name] = head
            if stored > 0 { publish("history", ["head": head], to: otherDevices(of: session.name, except: session.device)) }
            return (200, ["head": head, "floor": 0, "stored": stored])
        case ("GET", "history") where path == "/v1/history/records":
            guard session.device != nil else { return error(403, "device_required") }
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let after = UInt64(query.first { $0.name == "after" }?.value ?? "0") ?? 0
            let limit = Int(query.first { $0.name == "limit" }?.value ?? "200") ?? 200
            let page = (history[session.name] ?? []).filter { $0.pos > after }.prefix(limit).map {
                ["pos": $0.pos, "id": Base64URL.encode($0.id), "blob": Base64URL.encode($0.blob)] as [String: Any]
            }
            return (200, ["records": Array(page), "head": historyHeads[session.name] ?? 0, "floor": 0])
        case ("POST", "history") where path == "/v1/history/forget":
            guard session.device != nil, let ids = (body["ids"] as? [String])?.compactMap(Base64URL.decode), !ids.isEmpty else {
                return error(400, "malformed")
            }
            forgotten[session.name, default: []].formUnion(ids)
            history[session.name]?.removeAll { ids.contains($0.id) }
            return (204, nil)
        case ("GET", "account") where path == "/v1/account/profile":
            guard let p = profiles[session.name] else { return (200, ["revision": 0, "blob": NSNull(), "updated_at": NSNull()]) }
            return (200, ["revision": p.revision, "blob": Base64URL.encode(p.blob), "updated_at": nowMs()])
        case ("PUT", "account") where path == "/v1/account/profile":
            guard let base = (body["base"] as? NSNumber)?.uint64Value, let blob = (body["blob"] as? String).flatMap(Base64URL.decode),
                  blob.count >= 45, blob.count <= 163_840, blob.first == 1
            else { return error(400, "bad_request") }
            let current = profiles[session.name]?.revision ?? 0
            guard base == current else {
                if base + 1 == current, profiles[session.name]?.blob == blob { return (200, ["revision": current]) }
                return (409, ["error": "revision_conflict", "message": "", "revision": current])
            }
            profiles[session.name] = (current + 1, blob)
            return (200, ["revision": current + 1])
        case ("POST", "devices") where path == "/v1/devices/me/prekeys":
            if let device = session.device { me.devices[device, default: []] += body["prekeys"] as? [[String: Any]] ?? [] }
            accounts[session.name] = me
            return (200, ["windows_ahead": 5])
        case ("PUT", "devices"), ("POST", "auth"): return (204, nil)
        case ("GET", "accounts") where parts.count == 4 && parts[3] == "devices":
            guard let id = ID16(uuidString: parts[2]), let name = byID[id], let a = accounts[name] else { return error(404, "not_found") }
            let now = nowMs()
            return (200, [
                "account_id": a.id.uuidString, "handle": a.handle as Any? ?? NSNull(), "deleted": false, "list": a.list as Any? ?? NSNull(),
                "devices": a.devices.map { device, prekeys -> [String: Any] in
                    // The current window's prekey and the next (api §4); the fake sends the first two.
                    _ = now
                    return ["device_id": device.uuidString, "dormant": false, "prekeys": Array(prekeys.prefix(2))]
                },
            ])
        case ("GET", "handles") where parts.count == 3:
            guard let a = accounts.values.first(where: { $0.handle == parts[2] }) else { return error(404, "not_found") }
            return (200, ["account_id": a.id.uuidString, "handle": parts[2]])
        case ("GET", "blocks"): return (200, ["accounts": []])
        case ("GET", "queue"):
            guard let device = session.device else { return error(403, "device_required") }
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let after = UInt64(query.first { $0.name == "after" }?.value ?? "0") ?? 0
            let rows = (queues[device] ?? []).filter { ($0["q"] as? UInt64 ?? 0) > after }
            return (200, ["rows": rows, "head": heads[device] ?? 0, "expired_through": 0, "retired_prekeys": []])
        case ("POST", "queue"):
            guard let device = session.device, let through = (body["through"] as? NSNumber)?.uint64Value else { return error(400, "malformed") }
            queues[device] = (queues[device] ?? []).filter { ($0["q"] as? UInt64 ?? 0) > through }
            return (200, ["acked_through": through])
        case ("POST", "bundles"):
            guard let device = session.device, let data = request.httpBody, let bundle = try? Wire.decode(Wire.BundleRequest.self, from: data),
                  var conversation = conversations[bundle.conversationID]
            else { return error(400, "malformed") }
            let key = device.uuidString + bundle.clientID.uuidString
            if var first = dedup[key] {
                duplicateBundles += 1
                first["duplicate"] = true
                return (200, first)
            }
            conversation.seq += 1
            conversations[bundle.conversationID] = conversation
            acceptedBundles += 1
            let at = nowMs()
            for e in bundle.envelopes {
                ciphertexts.append(e.ct.data)
                enqueue([
                    "kind": "envelope", "seq": conversation.seq, "at": at, "conversation_id": bundle.conversationID.uuidString,
                    "sender_account": me.id.uuidString, "sender_device": device.uuidString, "client_id": bundle.clientID.uuidString,
                    "class": e.envelopeClass.wireName, "notify": e.notify.wireName, "retract_seq": bundle.retractSeq as Any? ?? NSNull(),
                    "prekey_id": Base64URL.encode(e.prekeyID.data), "enc": Base64URL.encode(e.enc.data), "ct": Base64URL.encode(e.ct.data),
                ], to: e.deviceID)
            }
            let answer: [String: Any] = ["seq": conversation.seq, "accepted_at": at, "duplicate": false]
            dedup[key] = answer
            return (200, answer)
        case (_, "conversations") where parts.count >= 3:
            guard let id = ID16(uuidString: parts[2]) else { return error(404, "not_found") }
            let tail = parts.count > 3 ? parts[3] : ""
            if method == "POST", tail == "commits" {
                guard let c = (body["commit"] as? String).flatMap(Base64URL.decode), let sig = (body["sig"] as? String).flatMap(Base64URL.decode),
                      let commit = try? SignedCommit(c: c, sig: sig)
                else { return error(400, "malformed") }
                if let existing = conversations[id] {
                    return (409, ["error": "exists", "message": "", "commit": existing.commit["commit"]!, "sig": existing.commit["sig"]!])
                }
                let members = commit.commit.members.map(\.account)
                conversations[id] = Conversation(commit: ["seq": 1, "commit": body["commit"]!, "sig": body["sig"]!], members: members)
                for member in members {
                    guard let name = byID[member] else { continue }
                    for device in accounts[name]!.devices.keys {
                        enqueue(["kind": "commit", "seq": 1, "at": nowMs(), "conversation_id": id.uuidString, "commit": body["commit"]!, "sig": body["sig"]!], to: device)
                    }
                }
                return (200, ["seq": 1, "membership_version": 1, "bundle_seq": NSNull(), "duplicate": false])
            }
            guard let conversation = conversations[id] else { return error(404, "not_found") }
            if method == "GET", tail == "commits" { return (200, ["membership_version": 1, "commits": [conversation.commit]]) }
            if method == "GET", tail.isEmpty {
                return (200, [
                    "id": id.uuidString, "kind": "dm", "membership_version": 1, "last_seq": conversation.seq, "muted_until": NSNull(),
                    "generation": NSNull(),
                    "members": conversation.members.map { ["account_id": $0.uuidString, "role": "admin", "state": "accepted"] },
                ])
            }
            if method == "POST", tail == "read" { return (200, ["seq": body["seq"] as Any? ?? 0]) }
            return (204, nil)
        default:
            return error(404, "not_found")
        }
    }
}

/// A clock a test moves.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var offset: UInt64 = 0
    var now: UInt64 { lock.withLock { UInt64(Date().timeIntervalSince1970 * 1000) + offset } }
    func advance(_ seconds: Double) { lock.withLock { offset += UInt64(seconds * 1000) } }
}

/// Records the waits the engine asks for, and returns at once.
final class Sleeps: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [TimeInterval] = []
    var all: [TimeInterval] { lock.withLock { values } }
    func record(_ value: TimeInterval) { lock.withLock { values.append(value) } }
}
