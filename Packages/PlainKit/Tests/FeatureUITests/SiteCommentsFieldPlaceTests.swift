#if os(iOS)
import BrowserCore
@testable import FeatureUI
import SwiftUI
import Testing
import UIKit

/// The sheet's one text view outlives the views around it: as the thread goes from comments to none
/// and back, it must not be left at the sheet's top, under the header, where it takes no taps.
@MainActor @Suite(.serialized) struct SiteCommentsFieldPlaceTests {
    @MainActor private struct Sheet {
        let model: SiteCommentsModel
        let window: UIWindow

        init(
            _ scenario: SiteCommentsFixture, hiddenList: Bool = false, edit: @escaping (inout ScriptedSiteComments.Script) -> Void = { _ in }
        ) async throws {
            var model = SiteCommentsFixtures.model(for: scenario) { script, _ in edit(&script) }
            if hiddenList {
                await model.load()
                model.openHidden()
                model = try #require(model.hiddenList).model
            }
            self.model = model
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 812))
            window.rootViewController = UIHostingController(rootView: SiteCommentsView(model: model))
            window.makeKeyAndVisible()
            try await wait("the thread shows") { [model] in model.phase == .thread }
            await rest()
        }

        /// At most 30 s.
        func wait(_ what: Comment, until done: () -> Bool) async throws {
            let end = ContinuousClock.now + .seconds(30)
            while !done(), ContinuousClock.now < end { await turn() }
            try #require(done(), what)
        }

        func rest() async {
            let end = ContinuousClock.now + .seconds(30)
            while !model.isIdleForTesting, ContinuousClock.now < end { await turn() }
            for _ in 0..<60 { await turn() }
        }

        /// The main thread is left free between looks, so SwiftUI's updates and transitions run.
        func turn() async {
            window.layoutIfNeeded()
            // The poll's interval (scripts/lib/test-sleeps.txt): nothing reports a transition's end.
            try? await Task.sleep(for: .milliseconds(20))
        }

        func expectFieldTakesTaps(_ step: Comment, sourceLocation: SourceLocation = #_sourceLocation) {
            let text = model.field.textView
            guard text.window === window else {
                Issue.record("\(step): the field is not on screen", sourceLocation: sourceLocation)
                return
            }
            let frame = text.convert(text.bounds, to: window)
            #expect(frame.minY > window.bounds.height - 120, "\(step): the field is at \(frame)", sourceLocation: sourceLocation)
            let hit = window.hitTest(CGPoint(x: frame.midX, y: window.bounds.height - 26 - window.safeAreaInsets.bottom), with: nil)
            #expect(hit?.isDescendant(of: text) == true, "\(step): a tap goes to \(hit.map { "\(type(of: $0))" } ?? "nothing")", sourceLocation: sourceLocation)
        }
    }

    private static let own = "The new page is so easy to read."

    /// The server answers after `answer` ms, then there is nothing or others' comments.
    @Test(arguments: [0, 50, 200, 400, 1000], [false, true])
    func afterTheOnlyCommentIsDeleted(answer: Int, othersCame: Bool) async throws {
        let sheet = try await Sheet(.ownAlone) { script in
            script.deleteTakes = .milliseconds(answer)
            if !othersCame { script.arrivals = [] }
        }
        defer { sheet.window.isHidden = true }
        sheet.expectFieldTakesTaps("at first")
        sheet.model.delete(try #require(sheet.model.threads.first).root)
        await sheet.rest()
        #expect(sheet.model.threads.count == (othersCame ? 2 : 0))
        sheet.expectFieldTakesTaps("after the delete")
    }

    @Test(arguments: [0, 50, 200, 900])
    func afterARefusedDelete(answer: Int) async throws {
        let sheet = try await Sheet(.deleteRefused) { $0.deleteTakes = .milliseconds(answer) }
        defer { sheet.window.isHidden = true }
        sheet.model.delete(try #require(sheet.model.threads.first).root)
        await sheet.rest()
        #expect(sheet.model.threads.count == 1)
        sheet.expectFieldTakesTaps("after the refusal")
    }

    @Test func postDeleteAndPostAgain() async throws {
        let sheet = try await Sheet(.empty)
        defer { sheet.window.isHidden = true }
        for round in 1...3 {
            sheet.model.draft = Self.own
            sheet.model.post()
            await sheet.rest()
            #expect(sheet.model.threads.count == 1)
            sheet.expectFieldTakesTaps("round \(round), posted")
            sheet.model.delete(try #require(sheet.model.threads.first).root)
            await sheet.rest()
            #expect(sheet.model.threads.isEmpty)
            sheet.expectFieldTakesTaps("round \(round), deleted")
        }
    }

    /// As it may be when Plain comes back to the front.
    @Test(arguments: [0, 100, 1000])
    func afterTheAccountWasAwayForAMoment(away: Int) async throws {
        let sheet = try await Sheet(.loaded)
        defer { sheet.window.isHidden = true }
        let account = sheet.model.account
        sheet.model.accountChanged(.settingUp)
        for _ in 0..<(away / 20) { await sheet.turn() }
        sheet.model.accountChanged(account)
        await sheet.rest()
        sheet.expectFieldTakesTaps("after the account came back")
    }

    /// The hidden list's field comes with a reply.
    @Test(arguments: [0, 60, 120, 200, 400])
    func afterAReplyInTheHiddenListStartedAgain(away: Int) async throws {
        let sheet = try await Sheet(.hidden, hiddenList: true)
        defer { sheet.window.isHidden = true }
        let comment = try #require(sheet.model.threads.first { sheet.model.canReply($0.root) }).root
        sheet.model.reply(to: comment)
        await sheet.rest()
        sheet.expectFieldTakesTaps("the first reply")
        sheet.model.cancelReply()
        for _ in 0..<(away / 20) { await sheet.turn() }
        sheet.model.reply(to: comment)
        await sheet.rest()
        sheet.expectFieldTakesTaps("the reply started again")
    }

    @Test(arguments: [0, 100, 200, 400])
    func afterCommentsWereOffForAMoment(away: Int) async throws {
        let sheet = try await Sheet(.loaded)
        defer { sheet.window.isHidden = true }
        let page = SiteCommentsPage(comments: sheet.model.threads.map(\.root))
        sheet.model.show(.failure(.off(.optedOut)))
        for _ in 0..<(away / 20) { await sheet.turn() }
        sheet.model.show(.success(page))
        await sheet.rest()
        sheet.expectFieldTakesTaps("on again")
    }

    @Test func afterTheThreadIsReadAgain() async throws {
        let sheet = try await Sheet(.loaded)
        defer { sheet.window.isHidden = true }
        await sheet.model.load()
        await sheet.rest()
        sheet.expectFieldTakesTaps("after the new read")
    }
}
#endif
