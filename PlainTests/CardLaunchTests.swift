import ActivityKit
import Messages
@testable import Plain
import PlainShared
import XCTest

/// The question a background launch asks (`CountdownActivities.startMessagesForACard`): is a
/// countdown card up, or does one appear? Two tests ask ActivityKit itself, in the hosted app.
@MainActor
final class CardLaunchTests: XCTestCase {
    private static let tag = "launch-test"

    /// Only this class's cards: any other is somebody's.
    override func tearDown() async throws {
        for card in Activity<CountdownActivityAttributes>.activities where card.attributes.a == Self.tag {
            await card.end(nil, dismissalPolicy: .immediate)
        }
    }

    /// A card that ActivityKit lists (its list lags a request).
    private func putUpCard(endsIn seconds: Double) async throws {
        let now = Date().timeIntervalSince1970 * 1_000
        let card = try await SystemActivityKit(clock: nil, recordStore: nil).start(CountdownActivityStartRequest(
            accountTag: Self.tag, key: "launch-\(UUID().uuidString)", endServerMs: UInt64(now + seconds * 1_000),
            staleWallMs: UInt64(now + seconds * 1_000), initialStamp: Int64(now / 1_000), startIntentID: UUID().uuidString
        ))
        let id = card.id
        let listed = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in Activity<CountdownActivityAttributes>.activities.contains { $0.id == id } }, object: nil
        )
        await fulfillment(of: [listed], timeout: 10)
    }

    private func expectAStart() async {
        let started = expectation(description: "Messages started")
        CountdownActivities.startMessagesForACard(appears: { false }) { started.fulfill() }
        await fulfillment(of: [started], timeout: 10)
    }

    func testARunningCardStartsMessages() async throws {
        try await putUpCard(endsIn: 150)
        await expectAStart()
    }

    /// A card whose countdown is over is up until Plain ends it: Messages starts for it too.
    func testACardPastItsEndStartsMessages() async throws {
        try await putUpCard(endsIn: -5)
        await expectAStart()
    }

    func testACardThatAppearsLaterStartsMessages() async {
        let (cards, card) = AsyncStream.makeStream(of: Void.self)
        let waits = expectation(description: "it waits for a card")
        let started = expectation(description: "Messages started")
        var isUp = false
        CountdownActivities.startMessagesForACard(isUp: { false }, appears: {
            waits.fulfill()
            for await _ in cards { return true }
            return false
        }) {
            XCTAssertTrue(isUp, "started with no card up")
            started.fulfill()
        }
        await fulfillment(of: [waits], timeout: 10)
        isUp = true
        card.yield()
        await fulfillment(of: [started], timeout: 10)
    }

    /// The question never holds the main thread, which has the window to make.
    func testItAsksOffTheMainThread() async {
        let asked = expectation(description: "asked")
        CountdownActivities.startMessagesForACard(isUp: {
            XCTAssertFalse(Thread.isMainThread)
            asked.fulfill()
            return true
        }) {}
        await fulfillment(of: [asked], timeout: 10)
    }
}
