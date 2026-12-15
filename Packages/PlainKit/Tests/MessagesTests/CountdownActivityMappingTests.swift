import Foundation
@testable import Messages
import MessagesCore
import PlainShared
import Testing

/// L2 step D2a tests: `CountdownActivityAttributes` / `ContentState` wire decoding (`c`, `a`, `o`,
/// server-time `e`, `z`, `w`), pure bidirectional `CountdownActivityMapping`, runner start-intent
/// propagation, and the widget's pure wall-end clock-offset helper (plan §5.3, §13.4).
@Suite struct CountdownActivityMappingTests {
    private struct PushEnvelope: Decodable {
        struct APS: Decodable {
            var contentState: CountdownActivityAttributes.ContentState
            var attributes: CountdownActivityAttributes?
            var staleDate: Double?

            enum CodingKeys: String, CodingKey {
                case contentState = "content-state"
                case attributes
                case staleDate = "stale-date"
            }
        }

        var aps: APS
    }

    // MARK: 1. Pushed Card ({c, a, o: "p"} + {e, z, w})

    @Test func pushedCardMapsBothWaysFromServerGoldenPayloads() throws {
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()

        // Exact golden payloads from `server/internal/countdowns/countdowns_test.go`.
        let startGolden = #"{"aps":{"timestamp":1796400000,"event":"start","content-state":{"e":1796401200,"z":0,"w":1796400000},"stale-date":1796401200,"attributes-type":"CountdownActivityAttributes","attributes":{"c":"2IjN394M6ZDurAcUIrF4gA","a":"acctTag_0123456789abcd","o":"p"},"alert":{"title":{"loc-key":"COUNTDOWN"},"body":{"loc-key":"COUNTDOWN"}},"input-push-channel":"dHN0LXNyY2gtY2hubA=="}}"#
        let startEnv = try decoder.decode(PushEnvelope.self, from: Data(startGolden.utf8))
        let attrs = try #require(startEnv.aps.attributes)
        let runningState = startEnv.aps.contentState
        #expect(attrs == CountdownActivityAttributes(c: "2IjN394M6ZDurAcUIrF4gA", a: "acctTag_0123456789abcd", o: "p"))
        #expect(runningState == CountdownActivityAttributes.ContentState(e: 1_796_401_200, z: 0, w: 1_796_400_000))

        let staleDate = Date(timeIntervalSince1970: 1_796_401_170)
        let runningSnap = CountdownActivityMapping.snapshot(
            cardID: "push-1", attributes: attrs, state: runningState, staleDate: staleDate
        )
        #expect(runningSnap.id == "push-1")
        #expect(runningSnap.key == "2IjN394M6ZDurAcUIrF4gA")
        #expect(runningSnap.accountTag == "acctTag_0123456789abcd")
        #expect(runningSnap.isPushed == true)
        #expect(runningSnap.localStartIntentID == nil)
        #expect(runningSnap.content == CountdownCardContent(endServerMs: 1_796_401_200_000, zero: false, stamp: 1_796_400_000))
        #expect(runningSnap.appliedStamp == 1_796_400_000)
        #expect(runningSnap.staleWallMs == 1_796_401_170_000)

        // Reverse write of content always writes explicit `z = 0` and round-trips through JSON.
        let encodedRunning = CountdownActivityMapping.contentState(for: runningSnap.content)
        #expect(encodedRunning == CountdownActivityAttributes.ContentState(e: 1_796_401_200, z: 0, w: 1_796_400_000))
        let roundTrippedRunning = try decoder.decode(CountdownActivityAttributes.ContentState.self, from: try encoder.encode(encodedRunning))
        #expect(roundTrippedRunning == runningState)

        // Zero update payload (`z: 1`).
        let updateZeroGolden = #"{"aps":{"timestamp":1796401200,"event":"update","content-state":{"e":1796401200,"z":1,"w":1796401200},"stale-date":1796401200}}"#
        let zeroEnv = try decoder.decode(PushEnvelope.self, from: Data(updateZeroGolden.utf8))
        let zeroSnap = CountdownActivityMapping.snapshot(
            cardID: "push-1", attributes: attrs, state: zeroEnv.aps.contentState, staleDate: nil
        )
        #expect(zeroSnap.isPushed == true)
        #expect(zeroSnap.content == CountdownCardContent(endServerMs: 1_796_401_200_000, zero: true, stamp: 1_796_401_200))
        #expect(zeroSnap.appliedStamp == 1_796_401_200)
        #expect(zeroSnap.staleWallMs == nil)

        let encodedZero = CountdownActivityMapping.contentState(for: zeroSnap.content)
        #expect(encodedZero == CountdownActivityAttributes.ContentState(e: 1_796_401_200, z: 1, w: 1_796_401_200))
        let roundTrippedZero = try decoder.decode(CountdownActivityAttributes.ContentState.self, from: try encoder.encode(encodedZero))
        #expect(roundTrippedZero == zeroEnv.aps.contentState)
    }

    // MARK: 2. Local Card ("l.<id>")

    @Test func localCardMapsBothWaysAcrossStartVerificationRetimeAndRelaunch() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let request = CountdownActivityStartRequest(
            accountTag: "acctTag_local_A",
            key: "k-local-1",
            endServerMs: 1_796_401_200_500,
            staleWallMs: 1_796_401_155_000,
            initialStamp: 1_796_400_059,
            startIntentID: "intent-uuid-1234"
        )
        let payload = CountdownActivityMapping.startPayload(for: request)
        #expect(payload.attributes == CountdownActivityAttributes(c: "k-local-1", a: "acctTag_local_A", o: "l.intent-uuid-1234"))
        #expect(payload.state == CountdownActivityAttributes.ContentState(e: 1_796_401_200.5, z: 0, w: 1_796_400_059))
        #expect(payload.staleDate == Date(timeIntervalSince1970: 1_796_401_155))

        // Persist through JSON (simulating ActivityKit storage across process relaunch).
        let decodedAttrs = try decoder.decode(CountdownActivityAttributes.self, from: try encoder.encode(payload.attributes))
        let decodedState = try decoder.decode(CountdownActivityAttributes.ContentState.self, from: try encoder.encode(payload.state))
        let startSnap = CountdownActivityMapping.snapshot(
            cardID: "act-local-1", attributes: decodedAttrs, state: decodedState, staleDate: payload.staleDate
        )
        #expect(startSnap.id == "act-local-1")
        #expect(startSnap.key == "k-local-1")
        #expect(startSnap.accountTag == "acctTag_local_A")
        #expect(startSnap.isPushed == false)
        #expect(startSnap.localStartIntentID == "intent-uuid-1234")
        #expect(startSnap.content == CountdownCardContent(endServerMs: 1_796_401_200_500, zero: false, stamp: 1_796_400_059))
        #expect(startSnap.appliedStamp == 1_796_400_059)
        #expect(startSnap.staleWallMs == 1_796_401_155_000)

        // Verification update (`w` promoted from `w - 1` to `w`), then +5 extension + zero update.
        let extendedContent = CountdownCardContent(endServerMs: 1_796_401_500_500, zero: true, stamp: 1_796_400_060)
        let extendedState = CountdownActivityMapping.contentState(for: extendedContent)
        #expect(extendedState == CountdownActivityAttributes.ContentState(e: 1_796_401_500.5, z: 1, w: 1_796_400_060))
        let extendedStale = CountdownActivityMapping.staleDate(forWallMs: 1_796_401_455_000)
        let decodedExtended = try decoder.decode(CountdownActivityAttributes.ContentState.self, from: try encoder.encode(extendedState))

        let dummyDrawn = CountdownRecordContent(
            rev: 3, accountTag: "acctTag_local_A", key: "k-local-1", conversationID: "c1", messageID: "m1",
            words: .full, label: "Squads", senderName: "Ana", startServerMs: 1_796_400_000_000,
            selection: .going, buttons: false, serverMinusWallMs: 45_500, goingNames: [], isMine: false
        )
        let beforeRelaunch = CountdownActivityMapping.snapshot(
            cardID: "act-local-1", attributes: decodedAttrs, state: decodedExtended, staleDate: extendedStale,
            drawn: dummyDrawn, drawnWallMs: 1_796_401_460_000, isStaleAtDraw: true
        )
        let afterRelaunch = CountdownActivityMapping.snapshot(
            cardID: "act-local-1", attributes: decodedAttrs, state: decodedExtended, staleDate: extendedStale
        )
        #expect(afterRelaunch.id == beforeRelaunch.id)
        #expect(afterRelaunch.key == beforeRelaunch.key)
        #expect(afterRelaunch.accountTag == beforeRelaunch.accountTag)
        #expect(afterRelaunch.isPushed == beforeRelaunch.isPushed)
        #expect(afterRelaunch.localStartIntentID == beforeRelaunch.localStartIntentID)
        #expect(afterRelaunch.content == beforeRelaunch.content)
        #expect(afterRelaunch.appliedStamp == beforeRelaunch.appliedStamp)
        #expect(afterRelaunch.staleWallMs == beforeRelaunch.staleWallMs)
        #expect(afterRelaunch.drawn == nil && afterRelaunch.drawnWallMs == nil && afterRelaunch.isStaleAtDraw == false)

        // Dotted intent IDs preserve dots; empty "l." is local with nil parsed intent ID.
        let dotted = CountdownActivityMapping.snapshot(
            cardID: "a1", attributes: CountdownActivityAttributes(c: "k", a: "t", o: "l.part1.part2"),
            state: CountdownActivityAttributes.ContentState(e: 100, z: 0, w: 10), staleDate: nil
        )
        #expect(dotted.isPushed == false && dotted.localStartIntentID == "part1.part2")

        let emptyLocal = CountdownActivityMapping.snapshot(
            cardID: "a2", attributes: CountdownActivityAttributes(c: "k", a: "t", o: "l."),
            state: CountdownActivityAttributes.ContentState(e: 100, z: 0, w: 10), staleDate: nil
        )
        #expect(emptyLocal.isPushed == false && emptyLocal.localStartIntentID == nil)
    }

    @Test func runnerPopulatesStartIntentIDOnLocalCardStart() async throws {
        let fold = CountdownEffectsRunnerTests.sampleFold()
        let env = CountdownEffectsRunnerTests.makeEnv(fold: fold)
        await env.runner.runPassAndWait()

        let card = try #require(env.activityKit.liveSnapshot().first)
        #expect(card.isPushed == false)
        let intentID = try #require(card.localStartIntentID)
        #expect(!intentID.isEmpty)
        #expect(env.facts.localState(for: fold.key).startIntentCardID == nil)
    }

    // MARK: 3. Pre-L2 / Missing Optional Fields (No `a`, No `o`, `z` Absent, `w` Absent)

    @Test func legacyCardWithoutAccountOriginZeroOrStampDecodesAndMapsAsPushed() throws {
        let decoder = JSONDecoder()

        let bareAttrs = try decoder.decode(CountdownActivityAttributes.self, from: Data(#"{"c":"k_legacy"}"#.utf8))
        #expect(bareAttrs == CountdownActivityAttributes(c: "k_legacy", a: nil, o: nil))

        let bareState = try decoder.decode(CountdownActivityAttributes.ContentState.self, from: Data(#"{"e":1796401200}"#.utf8))
        #expect(bareState == CountdownActivityAttributes.ContentState(e: 1_796_401_200, z: nil, w: nil))

        let snap = CountdownActivityMapping.snapshot(
            cardID: "old-1", attributes: bareAttrs, state: bareState, staleDate: Date(timeIntervalSince1970: 1_796_401_200)
        )
        #expect(snap.key == "k_legacy")
        #expect(snap.accountTag == nil)
        #expect(snap.isPushed == true)
        #expect(snap.localStartIntentID == nil)
        #expect(snap.content == CountdownCardContent(endServerMs: 1_796_401_200_000, zero: false, stamp: 0))
        #expect(snap.appliedStamp == 0)
        #expect(snap.staleWallMs == 1_796_401_200_000)

        // Card with `a` present but no `o`: still treated as pushed (§13.4).
        let withAccountNoOrigin = try decoder.decode(
            CountdownActivityAttributes.self,
            from: Data(#"{"c":"k_legacy","a":"acctA"}"#.utf8)
        )
        let stateWithZeroNoStamp = try decoder.decode(
            CountdownActivityAttributes.ContentState.self,
            from: Data(#"{"e":1796401200,"z":1}"#.utf8)
        )
        let snap2 = CountdownActivityMapping.snapshot(
            cardID: "old-2", attributes: withAccountNoOrigin, state: stateWithZeroNoStamp, staleDate: nil
        )
        #expect(snap2.accountTag == "acctA")
        #expect(snap2.isPushed == true)
        #expect(snap2.localStartIntentID == nil)
        #expect(snap2.content == CountdownCardContent(endServerMs: 1_796_401_200_000, zero: true, stamp: 0))
        #expect(snap2.appliedStamp == 0)
    }

    // MARK: 4. Widget Wall-End Conversion Pure Helper (PlainShared)

    @Test func widgetWallEndConversionAppliesRecordOffsetAndIgnoresStamp() {
        let serverEnd = 1_796_401_200.0
        let stateA = CountdownActivityAttributes.ContentState(e: serverEnd, z: 0, w: 1_796_400_000)
        let stateB = CountdownActivityAttributes.ContentState(e: serverEnd, z: 0, w: 1_796_400_999)

        // No record (nil offset) -> `e` as is.
        #expect(CountdownActivityAttributes.ContentState.wallEndSeconds(serverEndSeconds: serverEnd, offsetSeconds: nil) == serverEnd)
        #expect(stateA.wallEnd(for: nil) == Date(timeIntervalSince1970: serverEnd))

        func makeRecord(offset: Double) -> CountdownActivityRecord {
            CountdownActivityRecord(
                key: "k1", conversationID: "c1", messageID: "m1", label: "Squads", sender: "Ana",
                start: 1_796_400_600, canAnswer: true, answer: nil, rev: 1, offset: offset, accountTag: "acctA"
            )
        }

        // Offset 0 -> `e` as is.
        #expect(stateA.wallEnd(for: makeRecord(offset: 0)) == Date(timeIntervalSince1970: serverEnd))

        // Positive offset (server 45 s ahead of phone wall clock): wallEnd = e - 45.
        let aheadRecord = makeRecord(offset: 45)
        #expect(CountdownActivityAttributes.ContentState.wallEndSeconds(serverEndSeconds: serverEnd, offsetSeconds: 45) == serverEnd - 45)
        #expect(stateA.wallEnd(for: aheadRecord) == Date(timeIntervalSince1970: serverEnd - 45))

        // Negative offset (server 30 s behind phone wall clock): wallEnd = e + 30.
        let behindRecord = makeRecord(offset: -30)
        #expect(CountdownActivityAttributes.ContentState.wallEndSeconds(serverEndSeconds: serverEnd, offsetSeconds: -30) == serverEnd + 30)
        #expect(stateA.wallEnd(for: behindRecord) == Date(timeIntervalSince1970: serverEnd + 30))

        // Fractional offset preserved accurately.
        #expect(stateA.wallEnd(for: makeRecord(offset: 12.5)) == Date(timeIntervalSince1970: serverEnd - 12.5))

        // View never depends on `w`.
        #expect(stateA.wallEnd(for: aheadRecord) == stateB.wallEnd(for: aheadRecord))

        // "Now" check boundary under clock skew:
        // Server is +60 s ahead of wall -> wallEnd = serverEnd - 60.
        // At phone wall time `serverEnd - 50`, countdown already reached zero on wall clock.
        let phoneWallNow = Date(timeIntervalSince1970: serverEnd - 50)
        #expect(stateA.wallEnd(for: makeRecord(offset: 60)) <= phoneWallNow)
        // Conversely, server is -60 s behind wall -> wallEnd = serverEnd + 60.
        // At phone wall time `serverEnd + 10`, countdown still has 50 s left on wall clock.
        let skewedPhoneWallNow = Date(timeIntervalSince1970: serverEnd + 10)
        #expect(stateA.wallEnd(for: makeRecord(offset: -60)) > skewedPhoneWallNow)
    }

    // MARK: 5. Account-Tag Matching & Cross-Account Card Isolation (B1, §13.4)

    @Test func recordAccountTagMatchingRequiresNonEmptyExactMatch() {
        func makeRecord(accountTag: String?) -> CountdownActivityRecord {
            CountdownActivityRecord(
                key: "k1", conversationID: "c1", messageID: "m1", label: "Squads", sender: "Ana",
                start: 1_796_400_600, canAnswer: true, answer: nil, rev: 1, offset: 0, accountTag: accountTag
            )
        }

        let recordA = makeRecord(accountTag: "acctA")
        let recordEmpty = makeRecord(accountTag: "")
        let recordNil = makeRecord(accountTag: nil)

        // Exact non-empty match succeeds; every mismatch, empty, or nil fails closed.
        #expect(recordA.matches(cardAccountTag: "acctA") == true)
        #expect(recordA.matches(cardAccountTag: "acctB") == false)
        #expect(recordA.matches(cardAccountTag: "") == false)
        #expect(recordA.matches(cardAccountTag: nil) == false)

        #expect(recordEmpty.matches(cardAccountTag: "acctA") == false)
        #expect(recordEmpty.matches(cardAccountTag: "") == false)
        #expect(recordEmpty.matches(cardAccountTag: nil) == false)

        #expect(recordNil.matches(cardAccountTag: "acctA") == false)
        #expect(recordNil.matches(cardAccountTag: "") == false)
        #expect(recordNil.matches(cardAccountTag: nil) == false)

        #expect(CountdownActivityRecord.matchesAccountTag("acctA", cardAccountTag: "acctA") == true)
        #expect(CountdownActivityRecord.matchesAccountTag("acctB", cardAccountTag: "acctA") == false)
        #expect(CountdownActivityRecord.matchesAccountTag("acctB", cardAccountTag: "") == false)
        #expect(CountdownActivityRecord.matchesAccountTag("acctB", cardAccountTag: nil) == false)
        #expect(CountdownActivityRecord.matchesAccountTag("", cardAccountTag: "acctA") == false)
        #expect(CountdownActivityRecord.matchesAccountTag("", cardAccountTag: "") == false)
        #expect(CountdownActivityRecord.matchesAccountTag(nil, cardAccountTag: "acctA") == false)
        #expect(CountdownActivityRecord.matchesAccountTag(nil, cardAccountTag: nil) == false)
    }

    @Test func crossAccountCardRendersGenericAndDropsButtonAnswers() async throws {
        // Account B is signed in and holds a running group countdown on shared key "k1".
        let fold = CountdownEffectsRunnerTests.sampleFold(key: "k1", answer: .going)
        let env = FakeCountdownEnvironment(accountTag: "acctB", serverNowMs: CountdownEffectsRunnerTests.nowMs)
        env.facts.setFold(fold)
        await env.runner.runPassAndWait()

        let recordB = try #require(env.recordStore.record(for: "k1"))
        #expect(recordB.accountTag == "acctB")
        let wallNow = env.clock.wallNowMs()

        // Same key: only B's card renders B's record; A's card, empty, and nil render generic (nil).
        #expect(env.recordStore.renderCard(for: "k1", cardAccountTag: "acctB", wallNowMs: wallNow, staleWallMs: nil) == recordB)
        #expect(env.recordStore.renderCard(for: "k1", cardAccountTag: "acctA", wallNowMs: wallNow, staleWallMs: nil) == nil)
        #expect(env.recordStore.renderCard(for: "k1", cardAccountTag: "", wallNowMs: wallNow, staleWallMs: nil) == nil)
        #expect(env.recordStore.renderCard(for: "k1", cardAccountTag: nil, wallNowMs: wallNow, staleWallMs: nil) == nil)

        // Button taps from A's card (or empty/nil tag) are dropped without touching B's state.
        await env.runner.handleCardAnswer(.late, for: "k1", cardAccountTag: "acctA")
        await env.runner.handleCardAnswer(.out, for: "k1", cardAccountTag: "acctA")
        await env.runner.handleCardAnswer(.out, for: "k1", cardAccountTag: "")
        await env.runner.handleCardAnswer(.out, for: "k1", cardAccountTag: nil)
        await env.runner.waitUntilSettled()

        let journalAfterDropped = try await env.facts.journal.snapshot(for: "acctB")
        #expect(journalAfterDropped.entries.isEmpty)
        #expect(env.facts.actions(for: "k1").isEmpty)
        #expect(env.facts.localState(for: "k1").stopMark == false)
        #expect(env.notifications.pendingSnapshot().count == 1)
        #expect(env.activityKit.liveSnapshot().count == 1)

        // Matching account B's card tap succeeds and drains into one queued action.
        await env.runner.handleCardAnswer(.late, for: "k1", cardAccountTag: "acctB")
        await env.runner.waitUntilSettled()
        let actionsAfterB = env.facts.actions(for: "k1")
        #expect(actionsAfterB.count == 1)
        #expect(actionsAfterB[0].value == .late)
        #expect(actionsAfterB[0].key == "k1")
        #expect(actionsAfterB[0].sentState == .queued)

        // Signed out: even B's card tap is dropped.
        env.facts.mutate { $0.signedInAccountTag = nil }
        await env.runner.handleCardAnswer(.out, for: "k1", cardAccountTag: "acctB")
        await env.runner.waitUntilSettled()
        let journalAfterSignOutTap = try await env.facts.journal.snapshot(for: "acctB")
        #expect(journalAfterSignOutTap.entries.isEmpty)
        #expect(env.facts.actions(for: "k1").count == 1)
        #expect(env.facts.localState(for: "k1").stopMark == false)
    }
}
