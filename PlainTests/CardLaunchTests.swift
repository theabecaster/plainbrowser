import ActivityKit
import Messages
@testable import Plain
import PlainShared
import XCTest

/// The question a background launch asks (`CountdownActivities.startMessagesForACard`): is a
/// countdown card up, or does one appear? Against ActivityKit itself, in the hosted app.
@MainActor
final class CardLaunchTests: XCTestCase {
    override func setUp() async throws { await endCards() }
    override func tearDown() async throws { await endCards() }

    private func endCards() async {
        for card in Activity<CountdownActivityAttributes>.activities {
            await card.end(nil, dismissalPolicy: .immediate)
        }
        let gone = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in Activity<CountdownActivityAttributes>.activities.isEmpty }, object: nil
        )
        await fulfillment(of: [gone], timeout: 10)
    }

    private func putUpCard(endsIn seconds: Double) async throws {
        let now = Date().timeIntervalSince1970 * 1_000
        _ = try await SystemActivityKit(clock: nil, recordStore: nil).start(CountdownActivityStartRequest(
            accountTag: "launch-test", key: "launch-\(UUID().uuidString)", endServerMs: UInt64(now + seconds * 1_000),
            staleWallMs: UInt64(now + seconds * 1_000), initialStamp: Int64(now / 1_000), startIntentID: UUID().uuidString
        ))
    }

    func testARunningCardStartsMessages() async throws {
        try await putUpCard(endsIn: 150)
        let started = expectation(description: "Messages started")
        CountdownActivities.startMessagesForACard { started.fulfill() }
        await fulfillment(of: [started], timeout: 5)
    }

    /// A card whose countdown is over is still up until Plain ends it: Messages starts for it too.
    func testACardPastItsEndStartsMessages() async throws {
        try await putUpCard(endsIn: -5)
        let started = expectation(description: "Messages started")
        CountdownActivities.startMessagesForACard { started.fulfill() }
        await fulfillment(of: [started], timeout: 5)
    }

    func testACardThatAppearsLaterStartsMessagesOnce() async throws {
        let started = expectation(description: "Messages started")
        started.assertForOverFulfill = true
        var isUp = false
        CountdownActivities.startMessagesForACard {
            XCTAssertTrue(isUp, "started with no card up")
            started.fulfill()
        }
        // Asked after the check's own question, so the check has found no card and waits.
        let none = await Task.detached(priority: .background) { Activity<CountdownActivityAttributes>.activities.isEmpty }.value
        XCTAssertTrue(none)
        isUp = true
        try await putUpCard(endsIn: 150)
        await fulfillment(of: [started], timeout: 5)
    }
}
