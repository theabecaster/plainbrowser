import AppIntents
import BrowserCore
@testable import Plain
import PlainShared
import XCTest

/// Performs each App Intent inside the app and checks the command it hands the browser. The
/// scene's handler is swapped for a recorder for each test, then put back.
///
/// The host app is isolated: Smoke.xctestplan passes `-PlainInMemoryStore` to it, so it never
/// opens the owner's store, App Group, Spotlight or widgets (scripts/lib/check-isolation.zsh
/// checks the plan). Each test stops first if the host is not isolated.
@MainActor
final class IntentTests: XCTestCase {
    private var received: [PlainCommand] = []
    private var receivedCountdownAnswers: [(key: String, answer: String, accountTag: String?)] = []
    private var sceneHandler: ((PlainCommand) -> Void)?

    override func setUp() async throws {
        guard TestIsolation.isActive else {
            XCTFail("the host app is not isolated; Smoke.xctestplan must pass -PlainInMemoryStore")
            throw XCTSkip("not isolated")
        }
        sceneHandler = CommandInbox.shared.handler
        received = []
        CommandInbox.shared.handler = { [unowned self] in self.received.append($0) }
    }

    override func tearDown() async throws {
        CommandInbox.shared.handler = sceneHandler
    }

    func testSearchSendsTheQuery() async throws {
        let intent = SearchIntent()
        intent.criteria = StringSearchCriteria(term: "  liquid glass  ")
        _ = try await intent.perform()
        XCTAssertEqual(received, [.search("liquid glass")])
    }

    func testAnEmptySearchFocusesTheField() async throws {
        let intent = SearchIntent()
        intent.criteria = StringSearchCriteria(term: " ")
        _ = try await intent.perform()
        XCTAssertEqual(received, [.focusSearch])
    }

    func testOpenURLFixesUpABareAddress() async throws {
        _ = try await OpenPageIntent(url: URL(string: "apple.com")!).perform()
        _ = try await OpenPageIntent(url: URL(string: "https://example.com/a")!).perform()
        XCTAssertEqual(received, [.open(URL(string: "https://apple.com")!), .open(URL(string: "https://example.com/a")!)])
    }

    func testOpenURLRefusesWhatIsNotAPage() async throws {
        do {
            _ = try await OpenPageIntent(url: URL(string: "two words")!).perform()
            XCTFail("expected an error")
        } catch {}
        XCTAssertEqual(received, [])
    }

    func testTabIntents() async throws {
        _ = try await NewTabIntent().perform()
        _ = try await NewPrivateTabIntent().perform()
        _ = try await ShowTabsIntent().perform()
        XCTAssertEqual(received, [.newTab, .newPrivateTab, .showTabs])
    }

    func testControlsOpenSearchOrAPrivateTab() async throws {
        _ = try await OpenPlainIntent(target: .search).perform()
        _ = try await OpenPlainIntent(target: .privateTab).perform()
        XCTAssertEqual(received, [.focusSearch, .newPrivateTab])
    }

    func testOpenFavoriteAndItsQuery() async throws {
        let favorites = [
            SharedFavorite(url: URL(string: "https://en.wikipedia.org")!, title: "Wikipedia"),
            SharedFavorite(url: URL(string: "https://github.com")!, title: "GitHub"),
        ]
        var query = FavoriteQuery()
        query.favorites = { favorites }
        let suggested = try await query.suggestedEntities()
        let matching = try await query.entities(matching: "hub")
        let byID = try await query.entities(for: ["https://github.com"])
        XCTAssertEqual(suggested.map(\.title), ["Wikipedia", "GitHub"])
        XCTAssertEqual(matching.map(\.title), ["GitHub"])
        XCTAssertEqual(byID.map(\.title), ["GitHub"])
        let github = try XCTUnwrap(matching.first)
        _ = try await OpenFavoriteIntent(target: github).perform()
        XCTAssertEqual(received, [.open(URL(string: "https://github.com")!)])
    }

    /// The six App Shortcuts are all declared (one dropped from the provider vanishes from
    /// Spotlight and Siri without a build error). That each phrase names the app is checked at
    /// build time: App Intents metadata extraction rejects a phrase without `.applicationName`.
    func testTheSixShortcutsAreDeclared() {
        XCTAssertEqual(PlainShortcuts.appShortcuts.count, 6)
    }

    /// A card's answer is performed only in the app's process, where its handler is: the intent
    /// is in the widget extension too, and iOS 27 runs an intent with no named target in any of
    /// them (fix-activity-locked).
    func testCountdownAnswerIntentRunsOnlyInTheApp() {
        XCTAssertEqual(CountdownAnswerIntent.allowedExecutionTargets, [.main])
    }

    /// B1: a Live Activity card button carries its card's `attributes.a` (`accountTag`) into
    /// `CountdownActivityActions.answer` so the app can reject cross-account or legacy-untagged taps.
    func testCountdownAnswerIntentCarriesAccountTag() async throws {
        let prior = CountdownActivityActions.answer
        defer { CountdownActivityActions.answer = prior }
        receivedCountdownAnswers = []
        CountdownActivityActions.answer = { [unowned self] key, answer, accountTag in
            self.receivedCountdownAnswers.append((key, answer, accountTag))
        }
        _ = try await CountdownAnswerIntent(key: "k1", answer: "in", accountTag: "acctA").perform()
        _ = try await CountdownAnswerIntent(key: "k1", answer: "out").perform()
        XCTAssertEqual(receivedCountdownAnswers.count, 2)
        XCTAssertEqual(receivedCountdownAnswers[0].key, "k1")
        XCTAssertEqual(receivedCountdownAnswers[0].answer, "in")
        XCTAssertEqual(receivedCountdownAnswers[0].accountTag, "acctA")
        XCTAssertEqual(receivedCountdownAnswers[1].key, "k1")
        XCTAssertEqual(receivedCountdownAnswers[1].answer, "out")
        XCTAssertNil(receivedCountdownAnswers[1].accountTag)
    }

    /// countdown-answer-pending: a button on a card drawn while an answer waited answers nothing,
    /// however late iOS hands its tap to Plain; the app only draws the card again.
    func testATapMadeDuringAWaitAnswersNothing() async throws {
        let prior = (CountdownActivityActions.answer, CountdownActivityActions.tappedDuringWait)
        defer { (CountdownActivityActions.answer, CountdownActivityActions.tappedDuringWait) = prior }
        receivedCountdownAnswers = []
        var redrawn: [String] = []
        CountdownActivityActions.answer = { [unowned self] key, answer, accountTag in
            self.receivedCountdownAnswers.append((key, answer, accountTag))
        }
        CountdownActivityActions.tappedDuringWait = { key, _ in redrawn.append(key) }
        _ = try await CountdownAnswerIntent(key: "k1", answer: "late", accountTag: "acctA", duringWait: true).perform()
        XCTAssertTrue(receivedCountdownAnswers.isEmpty)
        XCTAssertEqual(redrawn, ["k1"])
        _ = try await CountdownAnswerIntent(key: "k1", answer: "late", accountTag: "acctA").perform()
        XCTAssertEqual(receivedCountdownAnswers.map(\.answer), ["late"])
    }
}
