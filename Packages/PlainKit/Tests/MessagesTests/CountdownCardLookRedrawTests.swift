import Foundation
@testable import Messages
import MessagesCore
import Testing

/// The countdown card wears the chosen app icon's colors (countdown-card-colors): a change of icon
/// redraws every live card once, with its own content and stamp, and starts nothing.
@Suite(.timeLimit(.minutes(1))) struct CountdownCardLookRedrawTests {
    @Test func anIconChangeRedrawsEveryLiveCardOnceWithItsOwnStamp() async throws {
        let env = CountdownEffectsRunnerTests.makeEnv()
        await env.runner.runPassAndWait()
        let card = try #require(env.activityKit.liveSnapshot().first)
        let startsBefore = env.activityKit.startAttempts
        env.activityKit.clearUpdateCalls()

        await env.runner.redrawLiveCards()
        await env.runner.waitUntilIdle()

        let updates = env.activityKit.updateCalls.filter { $0.cardID == card.id }
        #expect(updates.count == 1)
        let update = try #require(updates.first)
        // The same content and stamp: a redraw, never new state or a newer stamp.
        #expect(update.content == card.content)
        #expect(update.timestampSeconds == card.content.stamp)
        #expect(env.activityKit.startAttempts == startsBefore)
        #expect(env.activityKit.liveSnapshot().count == 1)
    }

    @Test func noLiveCardNoWork() async {
        let env = CountdownEffectsRunnerTests.makeEnv()
        await env.runner.redrawLiveCards()
        await env.runner.waitUntilIdle()
        #expect(env.activityKit.updateCalls.isEmpty)
    }
}
