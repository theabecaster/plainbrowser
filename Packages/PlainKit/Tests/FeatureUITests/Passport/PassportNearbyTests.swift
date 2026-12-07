#if os(iOS)
import BrowserCore
import Foundation
import Messages
import Nearby
import Testing
@testable import FeatureUI

/// People Nearby's API for any screen (docs/research/nearby.md, "The API"): where you stand
/// with each person, live adds and accepts, and Add on someone who already added you accepting.
@MainActor
@Suite struct PassportNearbyTests {
    let service = PassportFixtureService.signedIn()
    let radio = ScriptedNearbyTransport()
    let server = ScriptedNearbyDirectory()

    private func settle(_ condition: @MainActor () -> Bool = { false }) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    /// People Nearby shown, with Leo heard.
    private func open() async -> (PassportNearby, PassportCoordinator, NearbySession.Person) {
        let leoID = "00000000-0000-7000-8000-000000000044"
        let leo = Friend(id: leoID, handle: "leo.m", name: "Leo")
        service.script.people["leo.m"] = PassportCheck(friend: leo, verified: false, state: .new)
        let broadcast = await server.add(name: "Leo", handle: "leo.m", accountID: leoID)
        let session = NearbySession(transport: radio, directory: server, me: PassportNearby.me(service), runsTimer: false)
        let nearby = PassportNearby(session: session, service: service)
        let coordinator = PassportCoordinator(service: service, authorizer: ScriptedAuthorizer(), environment: .dev)
        nearby.setShown(true)
        await settle { session.phase == .starting || session.phase == .looking }
        radio.emit(.radio(.ready))
        await settle()
        radio.emit(.heard(broadcast: broadcast))
        session.tick()
        await settle { !session.people.isEmpty }
        return (nearby, coordinator, session.people[0])
    }

    @Test func addSendsThenTheirAcceptMakesFriendsLive() async throws {
        let (nearby, coordinator, leo) = await open()
        #expect(nearby.relation(leo) == .none)
        await nearby.add(leo, coordinator: coordinator)
        #expect(nearby.relation(leo) == .sent)
        #expect(service.calls.contains("addNearby:leo.m"))
        service.simulateAccepted("conversation-leo.m")
        await settle { if case .friends = nearby.relation(leo) { true } else { false } }
        #expect(nearby.relation(leo) == .friends(conversationID: "conversation-leo.m"))
    }

    @Test func theirAddShowsLiveAndAddAcceptsIt() async throws {
        let (nearby, coordinator, leo) = await open()
        service.simulateNearbyAdd(by: Friend(id: leo.accountID, handle: "leo.m", name: "Leo"))
        await settle { !nearby.incoming.isEmpty }
        #expect(nearby.incoming.map(\.from.handle) == ["leo.m"])
        guard case .wantsYou(let requestID) = nearby.relation(leo) else {
            Issue.record("not wantsYou: \(nearby.relation(leo))")
            return
        }
        // Both tap Add: the second Add accepts, never a second request.
        await nearby.add(leo, coordinator: coordinator)
        #expect(service.calls.contains("accept:\(requestID)"))
        #expect(!service.calls.contains("addNearby:leo.m"))
        #expect(nearby.relation(leo) == .friends(conversationID: requestID))
        #expect(nearby.incoming.isEmpty)
    }

    @Test func aFriendWhoNeverAcceptedStillShowsSent() async throws {
        let (nearby, _, leo) = await open()
        // Leo is listed as a friend on this phone (a DM this account started), but the server
        // says his side is still a request.
        service.friends = [Friend(id: leo.accountID, handle: "leo.m", conversationID: "conversation-leo.m")]
        service.script.peerAccepted = false
        _ = nearby.relation(leo)
        await settle { nearby.relation(leo) == .sent }
        #expect(nearby.relation(leo) == .sent)
    }

    @Test func closingForgetsTheSessionsSteps() async throws {
        let (nearby, coordinator, leo) = await open()
        await nearby.add(leo, coordinator: coordinator)
        #expect(nearby.relation(leo) == .sent)
        nearby.setShown(false)
        #expect(nearby.session.phase == .idle)
        #expect(nearby.incoming.isEmpty)
        // The fixture still lists the outgoing request: still sent, from the service.
        #expect(nearby.relation(leo) == .sent)
    }
}
#endif
