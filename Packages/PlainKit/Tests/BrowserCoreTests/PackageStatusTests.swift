import BrowserCore
import Foundation
import Testing

/// A saved package's live status (docs/messages-api.md §16b): the answer's decoding, every state,
/// the error entries and missing members; the refresh rules, the back-off and the batches.
@Suite struct PackageStatusTests {
    private let now = Date(timeIntervalSince1970: 1_797_601_200)

    private func decode(_ json: String) throws -> [PackageStatusAnswer] {
        try PackageStatusDecoder.decode(Data(json.utf8), now: now)
    }

    private func status(_ answer: PackageStatusAnswer?) -> PackageStatus? {
        if case .status(let status) = answer { return status }
        return nil
    }

    // MARK: Decoding

    @Test func decodesAWholeEntry() throws {
        let answers = try decode("""
            {"packages": [{"code": "1Z999AA10123456784", "status": "in_transit", "carrier": "ups", "carrier_name": "UPS",
             "tracking_url": "https://www.ups.com/track?tracknum=1Z999AA10123456784",
             "last_event": {"text": "Departed from facility", "place": "Louisville, KY, US", "at": 1797600000000},
             "estimated_delivery": {"date": "2026-12-21", "from": null, "to": null},
             "updated_at": 1797600000000, "checked_at": 1797601200000, "refresh_after_s": 1800}]}
            """)
        let status = try #require(status(answers.first))
        #expect(answers.count == 1)
        #expect(status.key == "1Z999AA10123456784")
        #expect(status.state == .inTransit)
        #expect(status.carrierName == "UPS")
        #expect(status.lastEvent == .init(text: "Departed from facility", place: "Louisville, KY, US", at: Date(timeIntervalSince1970: 1_797_600_000)))
        #expect(status.estimate == .init(date: "2026-12-21"))
        #expect(status.estimate?.day == DateComponents(year: 2026, month: 12, day: 21))
        #expect(status.updatedAt == Date(timeIntervalSince1970: 1_797_600_000))
        #expect(status.checkedAt == Date(timeIntervalSince1970: 1_797_601_200))
        #expect(status.refreshAfter == now.addingTimeInterval(1800))
        #expect(!status.isFinal)
    }

    @Test(arguments: [
        ("pending", PackageStatus.State.pending), ("in_transit", .inTransit), ("out_for_delivery", .outForDelivery),
        ("delivered", .delivered), ("exception", .exception), ("not_found", .notFound), ("returned_to_mars", .unknown),
    ])
    func everyState(_ wire: String, _ state: PackageStatus.State) throws {
        let answers = try decode(#"{"packages": [{"code": "RB123456785US", "status": "\#(wire)", "refresh_after_s": 600}]}"#)
        #expect(status(answers.first)?.state == state)
    }

    @Test func deliveredAndZeroAreFinal() throws {
        let answers = try decode("""
            {"packages": [{"code": "AAAAAA5", "status": "delivered", "refresh_after_s": 0},
                          {"code": "AAAAAA1", "status": "in_transit", "refresh_after_s": 0}]}
            """)
        #expect(status(answers[0])?.refreshAfter == .distantFuture)
        #expect(status(answers[0])?.isFinal == true)
        #expect(status(answers[1])?.refreshAfter == .distantFuture)
    }

    @Test func missingOptionalMembersAreNil() throws {
        let answers = try decode("""
            {"packages": [{"code": "AAAAAA0", "status": "pending", "carrier": null, "carrier_name": null, "tracking_url": null,
                           "last_event": null, "estimated_delivery": null},
                          {"code": "AAAAAA4", "status": "out_for_delivery", "estimated_delivery": {"date": null, "from": 1797600000000, "to": 1797610000000},
                           "last_event": {"text": "Out for delivery", "place": null, "at": 1797600000000}}]}
            """)
        let pending = try #require(status(answers[0]))
        #expect(pending.carrierName == nil && pending.lastEvent == nil && pending.estimate == nil)
        #expect(pending.updatedAt == nil && pending.checkedAt == nil)
        #expect(pending.refreshAfter == now.addingTimeInterval(FixedChoices.packageStatusDefaultRefresh), "no refresh_after_s: the usual wait")
        let out = try #require(status(answers[1]))
        #expect(out.lastEvent?.place == nil)
        #expect(out.estimate?.date == nil)
        #expect(out.estimate?.from == Date(timeIntervalSince1970: 1_797_600_000))
        #expect(out.estimate?.expectedDate() == Date(timeIntervalSince1970: 1_797_600_000), "no day: the window's start")
    }

    @Test func errorEntriesAndTheRestOfTheBatch() throws {
        let answers = try decode("""
            {"packages": [{"code": "AAAAAA1", "error": "quota", "retry_after_s": 40000},
                          {"code": "AAAAAA2", "error": "unavailable", "retry_after_s": 120},
                          {"code": "AAAAAA3", "error": "something_new"},
                          {"status": "in_transit"},
                          {"code": "AAAAAA9", "status": "in_transit", "refresh_after_s": 1800}]}
            """)
        #expect(answers.map(\.key) == ["AAAAAA1", "AAAAAA2", "AAAAAA3", "AAAAAA9"], "an entry without a code is skipped")
        #expect(answers[0] == .failure(key: "AAAAAA1", .quota, retryAfter: 40000))
        #expect(answers[1] == .failure(key: "AAAAAA2", .unavailable, retryAfter: 120))
        #expect(answers[2] == .failure(key: "AAAAAA3", .unavailable, retryAfter: nil))
        #expect(status(answers[3])?.state == .inTransit)
    }

    @Test func aBrokenAnswerThrows() {
        #expect(throws: PackageStatusDecoder.Malformed.self) { try decode("[]") }
        #expect(throws: PackageStatusDecoder.Malformed.self) { try decode("not json") }
    }

    @Test func requestBodies() throws {
        let status = PackageStatusBody.status([.init(code: "1Z999AA10123456784", carrier: "ups"), .init(code: "RB123456785US", carrier: nil)])
        #expect(String(decoding: status, as: UTF8.self) == #"{"packages":[{"carrier":"ups","code":"1Z999AA10123456784"},{"code":"RB123456785US"}]}"#)
        #expect(String(decoding: PackageStatusBody.forget(["AAAAAA1"]), as: UTF8.self) == #"{"codes":["AAAAAA1"]}"#)
    }

    // MARK: The refresh rule

    private func package(_ key: String, received: Bool = false) -> PackageStatusPolicy.Package {
        .init(key: key, carrier: "ups", isReceived: received)
    }

    private func answered(_ key: String, _ state: PackageStatus.State, refreshAfter: Date) -> PackageStatusRecord {
        PackageStatusRecord(key: key, status: PackageStatus(key: key, state: state, refreshAfter: refreshAfter))
    }

    @Test func dueRules() {
        let packages = [
            package("NEWNEW1"),                    // never asked: due
            package("FRESH01"),                    // answered, not yet stale
            package("STALE01"),                    // answered, stale: due
            package("DONE005"),                    // delivered: never
            package("RECVD01", received: true),    // received: never
            package("WAIT001"),                    // backing off
            package("WAITED1"),                    // back-off over: due
            package("FORGET1"),                    // forget owed
            package("SHORT"),                      // not a key the server takes
            package("NEWNEW1"),                    // the same key twice: once
        ]
        let records: [String: PackageStatusRecord] = [
            "FRESH01": answered("FRESH01", .inTransit, refreshAfter: now.addingTimeInterval(60)),
            "STALE01": answered("STALE01", .inTransit, refreshAfter: now.addingTimeInterval(-1)),
            "DONE005": answered("DONE005", .delivered, refreshAfter: now.addingTimeInterval(-1)),
            "WAIT001": PackageStatusRecord(key: "WAIT001", failures: 2, retryAfter: now.addingTimeInterval(30)),
            "WAITED1": PackageStatusRecord(key: "WAITED1", failures: 2, retryAfter: now.addingTimeInterval(-30)),
            "FORGET1": PackageStatusRecord(key: "FORGET1", forgetOwed: true),
        ]
        #expect(PackageStatusPolicy.due(packages, records: records, now: now).map(\.key) == ["NEWNEW1", "STALE01", "WAITED1"])
    }

    @Test func askableKeys() {
        #expect(PackageStatusPolicy.isAskable("1Z999AA10123456784"))
        #expect(!PackageStatusPolicy.isAskable("ABC12"))
        #expect(!PackageStatusPolicy.isAskable(String(repeating: "A", count: 41)))
        #expect(!PackageStatusPolicy.isAskable("1z999aa10123456784"))
        #expect(!PackageStatusPolicy.isAskable("1Z 999"))
    }

    @Test func batchesOfTwenty() {
        let keys = (0..<45).map { "KEY\($0)" }
        let batches = PackageStatusPolicy.batches(keys)
        #expect(batches.map(\.count) == [20, 20, 5])
        #expect(batches.joined().map { $0 } == keys)
        #expect(PackageStatusPolicy.batches([String]()).isEmpty)
    }

    @Test func unavailableDoublesUpToAnHour() {
        let first = FixedChoices.packageStatusFirstBackoff
        #expect(PackageStatusPolicy.backoff(failures: 1, retryAfter: nil, doubling: true) == first)
        #expect(PackageStatusPolicy.backoff(failures: 2, retryAfter: nil, doubling: true) == first * 2)
        #expect(PackageStatusPolicy.backoff(failures: 3, retryAfter: 120, doubling: true) == 480)
        #expect(PackageStatusPolicy.backoff(failures: 1, retryAfter: 5, doubling: true) == first, "never less than the first back-off")
        #expect(PackageStatusPolicy.backoff(failures: 40, retryAfter: nil, doubling: true) == FixedChoices.packageStatusMaxBackoff)
    }

    @Test func quotaWaitsTheGivenTime() {
        #expect(PackageStatusPolicy.backoff(failures: 3, retryAfter: 40_000, doubling: false) == 40_000, "past the cap: the next UTC day")
        #expect(PackageStatusPolicy.backoff(failures: 1, retryAfter: nil, doubling: false) == FixedChoices.packageStatusFirstBackoff)
    }

    // MARK: The dev server's made-up statuses

    @Test func fakeFollowsTheLastCharacter() {
        let cases: [(String, PackageStatus.State)] = [
            ("AAAAAA0", .pending), ("AAAAAA1", .inTransit), ("AAAAAA2", .inTransit), ("AAAAAA3", .inTransit), ("AAAAAA9", .inTransit),
            ("AAAAAA4", .outForDelivery), ("AAAAAA5", .delivered), ("AAAAAA6", .delivered), ("AAAAAA7", .exception), ("AAAAAA8", .notFound),
            ("AAAAAAA", .inTransit), ("AAAAAAD", .outForDelivery), ("AAAAAAJ", .pending), ("RB123456785US", .inTransit),
        ]
        for (key, state) in cases {
            #expect(PackageStatusFake.state(for: key) == state, "\(key)")
        }
        let delivered = PackageStatusFake.status(for: "AAAAAA5", carrierName: "UPS", now: now)
        #expect(delivered.isFinal && delivered.refreshAfter == .distantFuture)
        #expect(PackageStatusFake.status(for: "AAAAAA8", carrierName: "UPS", now: now).carrierName == nil)
    }
}
