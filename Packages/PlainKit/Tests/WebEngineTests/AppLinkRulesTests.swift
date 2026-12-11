import BrowserCore
import Foundation
import Testing
@testable import WebEngine

/// Links that belong to an app: the pure rules (docs/research/app-links.md). Runs on macOS with
/// `swift test` too.
@Suite struct AppLinkRulesTests {
    private func url(_ string: String) -> URL { URL(string: string)! }
    private let chat = LinkSource.chat(conversation: "c", message: "m")

    // MARK: Schemes

    @Test func schemeClasses() {
        func kind(_ string: String) -> NavigationRules.ExternalScheme { NavigationRules.externalScheme(of: url(string)) }
        for direct in ["mailto:a@b.c", "sms:+1555", "tel:+1555", "telprompt:+1555", "facetime:a@b.c", "FaceTime-Audio:a@b.c"] {
            #expect(kind(direct) == .direct, "\(direct)")
        }
        #expect(kind("shortcuts://run-shortcut?name=x") == .alwaysAsk)
        #expect(kind("workflow://run") == .alwaysAsk)
        #expect(kind("spotify:track:1") == .generic)
        #expect(kind("maps://?q=Paris") == .generic)
        #expect(kind("itms-apps://apps.apple.com/app/id1") == .generic)
        #expect(kind("intent://scan/#Intent;scheme=zxing;end") == .intent)
        #expect(kind("plainbrowser://open?url=https://a.example") == .own)
        #expect(kind("plainbrowser.dev://tabs") == .own)
        #expect(kind("plainbrowserx://tabs") == .generic)
        // In-page schemes never get this far.
        #expect(NavigationRules.schemeKind(of: url("about:blank")) == .inPage)
    }

    @Test func intentFallbackIsOnlyAWebPage() {
        let fallback = { (string: String) in NavigationRules.intentFallback(URL(string: string)!) }
        #expect(
            fallback("intent://x/#Intent;scheme=app;package=com.x;S.browser_fallback_url=https%3A%2F%2Fa.example%2Fp%3Fq%3D1%262;end")
                == url("https://a.example/p?q=1&2")
        )
        #expect(fallback("intent://x/#Intent;S.browser_fallback_url=http://a.example/;end") == url("http://a.example/"))
        #expect(fallback("intent://x/#Intent;scheme=app;end") == nil)
        #expect(fallback("intent://x/") == nil)
        #expect(fallback("intent://x/#Intent;S.browser_fallback_url=javascript%3Aalert(1);end") == nil)
        #expect(fallback("intent://x/#Intent;S.browser_fallback_url=spotify%3Atrack;end") == nil)
        #expect(fallback("intent://x/#Intent;S.browser_fallback_url=https%3A%2F%2F;end") == nil)
        #expect(fallback("https://a.example/#Intent;S.browser_fallback_url=https%3A%2F%2Fb.example;end") == nil)
    }

    @Test func whatACustomSchemeDoes() {
        // real: a real tap on the web view. assisted: a link activation while VoiceOver runs
        // (tapped, but not provably the user's). none: a script.
        enum Tap { case real, assisted, none }
        let action = { (string: String, tap: Tap, main: Bool) in
            NavigationRules.externalAction(for: URL(string: string)!, tapped: tap != .none, realTap: tap == .real, isMainFrame: main)
        }
        // Mail, Messages, phone, FaceTime: at once on a real tap, a question otherwise.
        #expect(action("mailto:a@b.c", .real, true) == .open)
        #expect(action("tel:+1555", .real, false) == .open)
        #expect(action("mailto:a@b.c", .none, true) == .ask)
        #expect(action("mailto:a@b.c", .none, false) == .ignore)
        // An assistive activation cannot be told from a script's click: it asks, also in an iframe.
        #expect(action("mailto:a@b.c", .assisted, true) == .ask)
        #expect(action("tel:+1555", .assisted, false) == .ask)
        // Shortcuts always asks.
        #expect(action("shortcuts://run-shortcut?name=x", .real, true) == .ask)
        #expect(action("shortcuts://run-shortcut?name=x", .none, true) == .ask)
        // Any other scheme asks; an iframe only from a tap.
        #expect(action("spotify:track:1", .real, true) == .ask)
        #expect(action("spotify:track:1", .none, true) == .ask)
        #expect(action("spotify:track:1", .real, false) == .ask)
        #expect(action("spotify:track:1", .assisted, false) == .ask)
        #expect(action("spotify:track:1", .none, false) == .ignore)
        // intent: is never handed to iOS.
        let intent = "intent://x/#Intent;S.browser_fallback_url=https%3A%2F%2Fa.example%2F;end"
        #expect(action(intent, .real, true) == .load(url("https://a.example/")))
        #expect(action(intent, .none, true) == .ignore)
        #expect(action(intent, .assisted, true) == .ignore)
        #expect(action("intent://x/#Intent;scheme=app;end", .real, true) == .ignore)
        // Plain's own links: only from a real tap.
        #expect(action("plainbrowser://tabs", .real, true) == .own)
        #expect(action("plainbrowser://tabs", .assisted, true) == .ignore)
        #expect(action("plainbrowser://tabs", .none, true) == .ignore)
    }

    // MARK: Sources

    @Test func whichLinksAreOfferedToAnApp() {
        let check = { (source: LinkSource, string: String) in
            AppLinkRules.shouldCheck(source: source, url: URL(string: string)!, searchEngine: .google)
        }
        for source in [LinkSource.otherApp, chat, .comments, .card, .frameExit(tab: UUID())] {
            #expect(check(source, "https://open.spotify.com/track/1"), "\(source)")
        }
        // The user asked for Plain.
        #expect(!check(.system, "https://open.spotify.com/track/1"))
        // Only web links.
        #expect(!check(.otherApp, "spotify:track:1"))
        #expect(!check(.otherApp, "file:///etc/hosts"))
        // Plain's own domain, by exact suffix.
        #expect(!check(.otherApp, "https://plainbrowser.com/"))
        #expect(!check(.otherApp, "https://Share.PlainBrowser.com/p/1"))
        #expect(check(.otherApp, "https://plainbrowser.com.evil.example/"))
        #expect(check(.otherApp, "https://notplainbrowser.com/"))
        // The search engine's results and home pages stay in Plain; its other pages do not.
        #expect(!check(.otherApp, "https://www.google.com/search?q=plain"))
        #expect(!check(.otherApp, "https://google.com/"))
        #expect(!check(.otherApp, "https://www.google.com"))
        #expect(check(.otherApp, "https://www.google.com/maps/place/Paris"))
        #expect(check(.otherApp, "https://maps.google.com/"))
        // Another engine's pages are ordinary pages.
        #expect(AppLinkRules.shouldCheck(source: .otherApp, url: url("https://www.google.com/search?q=x"), searchEngine: .duckDuckGo))
        #expect(AppLinkRules.shouldCheck(source: .otherApp, url: url("https://www.google.com/search?q=x"), searchEngine: nil))
    }

    @Test func privateTabsAndSystemLinksGetNoRedirectWindow() {
        #expect(AppLinkRules.opensRedirectWindow(source: .otherApp, isPrivate: false))
        #expect(AppLinkRules.opensRedirectWindow(source: chat, isPrivate: false))
        #expect(AppLinkRules.opensRedirectWindow(source: .comments, isPrivate: false))
        #expect(AppLinkRules.opensRedirectWindow(source: .frameExit(tab: UUID()), isPrivate: false))
        #expect(!AppLinkRules.opensRedirectWindow(source: .otherApp, isPrivate: true))
        #expect(!AppLinkRules.opensRedirectWindow(source: .comments, isPrivate: true))
        #expect(!AppLinkRules.opensRedirectWindow(source: .system, isPrivate: false))
        #expect(!AppLinkRules.opensRedirectWindow(source: .card, isPrivate: false))
    }

    // MARK: Tapped

    @Test func tappedNeedsARealTapWithinTheWindow() {
        let now = ContinuousClock.now
        let tapped = { (activation: Bool, ago: Duration?) in
            AppLinkRules.isTapped(isLinkActivation: activation, lastTap: ago.map { now - $0 }, now: now)
        }
        #expect(tapped(true, .milliseconds(500)))
        #expect(tapped(true, .zero))
        #expect(tapped(true, .seconds(1)))
        // No touch (a script's click()), or a scroll (never recorded as a tap).
        #expect(!tapped(true, nil))
        // A tap too long ago.
        #expect(!tapped(true, .milliseconds(1500)))
        // A tap, but a script navigation.
        #expect(!tapped(false, .milliseconds(100)))
        // VoiceOver's activation has no touch on the web view.
        #expect(AppLinkRules.isTapped(isLinkActivation: true, lastTap: nil, now: now, assistiveActivation: true))
        #expect(!AppLinkRules.isTapped(isLinkActivation: false, lastTap: nil, now: now, assistiveActivation: true))
    }

    // MARK: Redirect window

    @Test func eachGetHopIsCheckedOnce() {
        var window = AppLinkRedirectWindow(first: url("https://t.example/1"), closesTab: true)
        // The first address was offered before the tab was made.
        #expect(window.hop(url: url("https://t.example/1"), method: "GET", isSameNavigation: true) == .pass)
        // A same-host hop counts: the path decides what an app claims, not the host.
        #expect(window.hop(url: url("https://t.example/2"), method: "GET", isSameNavigation: true) == .check)
        #expect(window.hop(url: url("https://open.example/track"), method: nil, isSameNavigation: true) == .check)
        #expect(window.hop(url: url("https://open.example/track"), method: "GET", isSameNavigation: true) == .pass)
        #expect(window.checks == 2)
        #expect(window.isOpen)
    }

    @Test func atMostFiveChecks() {
        var window = AppLinkRedirectWindow(first: url("https://t.example/0"), closesTab: true)
        for hop in 1...EngineChoices.appLinkRedirectChecks {
            #expect(window.hop(url: url("https://t.example/\(hop)"), method: "GET", isSameNavigation: true) == .check)
        }
        #expect(window.hop(url: url("https://t.example/6"), method: "GET", isSameNavigation: true) == .end)
        #expect(!window.isOpen)
        #expect(window.hop(url: url("https://t.example/7"), method: "GET", isSameNavigation: true) == .end)
        #expect(window.checks == 5)
    }

    @Test func aPostEndsTheWindow() {
        var window = AppLinkRedirectWindow(first: url("https://t.example/form"), closesTab: true)
        // A 307 keeping the POST is never replayed as a URL.
        #expect(window.hop(url: url("https://t.example/submit"), method: "POST", isSameNavigation: true) == .end)
        // The 303 after it is a GET, but the window is over.
        #expect(window.hop(url: url("https://open.example/done"), method: "GET", isSameNavigation: true) == .end)
    }

    @Test func anotherNavigationOrAnEndClosesTheWindow() {
        var window = AppLinkRedirectWindow(first: url("https://t.example/1"), closesTab: false)
        #expect(!window.closesTab)
        #expect(window.hop(url: url("https://b.example/"), method: "GET", isSameNavigation: false) == .end)
        #expect(!window.isOpen)
        var ended = AppLinkRedirectWindow(first: url("https://t.example/1"), closesTab: true)
        ended.end()
        #expect(ended.hop(url: url("https://t.example/2"), method: "GET", isSameNavigation: true) == .end)
    }

    // MARK: Return list

    @Test func aHostHandedToAnAppStaysInPlainForAMinute() {
        var list = AppLinkReturnList()
        let start = ContinuousClock.now
        list.note(url("https://open.spotify.com/track/1?si=abc"), at: start)
        // Other parameters, same host.
        #expect(list.contains(url("https://OPEN.spotify.com/track/1?utm=x"), at: start + .seconds(59)))
        #expect(!list.contains(url("https://open.spotify.com/track/1"), at: start + .seconds(61)))
        #expect(!list.contains(url("https://spotify.com/"), at: start + .seconds(1)))
        #expect(!list.contains(url("https://a.example/"), at: start))
        // A later handoff restarts the minute; stale hosts are dropped.
        list.note(url("https://b.example/"), at: start + .seconds(100))
        #expect(!list.contains(url("https://open.spotify.com/"), at: start + .seconds(101)))
        #expect(list.contains(url("https://b.example/x"), at: start + .seconds(101)))
    }

    // MARK: Prompt gate

    @Test func afterACancelOnlyATapAsksAgain() {
        var gate = ExternalPromptGate()
        #expect(gate.mayAsk(tapped: false))
        gate.didCancel()
        #expect(!gate.mayAsk(tapped: false))
        #expect(gate.mayAsk(tapped: true))
        // Only a navigation the user starts resets it (the caller never reports a script's or a reload).
        #expect(!gate.mayAsk(tapped: false))
        gate.userNavigated()
        #expect(gate.mayAsk(tapped: false))
    }

    // MARK: Arrival queue

    @Test func arrivalsWithAnAnswerInOrder() {
        var queue = ArrivalQueue<Int>()
        queue.add(1)
        #expect(queue.answer(1, opened: true) == [])
        #expect(queue.isEmpty)
        queue.add(2)
        #expect(queue.answer(2, opened: false) == [.show(2)])
        #expect(queue.isEmpty)
    }

    @Test func arrivalsKeepTheirOrderWhenAnswersComeReversed() {
        var queue = ArrivalQueue<Int>()
        queue.add(1)
        queue.add(2)
        queue.add(3)
        #expect(queue.answer(3, opened: false) == [])
        #expect(queue.answer(2, opened: true) == [])
        #expect(queue.answer(1, opened: false) == [.show(1), .show(3)])
        #expect(queue.isEmpty)
    }

    @Test func aSilentCheckShowsItsTabUnloadedAndLetsTheNextThrough() {
        var queue = ArrivalQueue<Int>()
        queue.add(1)
        queue.add(2)
        // The second answers first and waits behind the first.
        #expect(queue.answer(2, opened: false) == [])
        // The first's 3 s mark: its unloaded tab, then the second's.
        #expect(queue.timeOut(1) == [.showUnloaded(1), .show(2)])
        #expect(!queue.isEmpty)
        // The late answer loads the unloaded tab; a second answer changes nothing.
        #expect(queue.answer(1, opened: false) == [.load(1)])
        #expect(queue.answer(1, opened: true) == [])
        #expect(queue.isEmpty)
    }

    @Test func aLateAppAnswerClosesTheUnloadedTab() {
        var queue = ArrivalQueue<Int>()
        queue.add(1)
        #expect(queue.timeOut(1) == [.showUnloaded(1)])
        #expect(queue.timeOut(1) == [])
        #expect(queue.answer(1, opened: true) == [.close(1)])
    }

    @Test func aTimeoutAfterTheAnswerDoesNothing() {
        var queue = ArrivalQueue<Int>()
        queue.add(1)
        #expect(queue.answer(1, opened: false) == [.show(1)])
        #expect(queue.timeOut(1) == [])
        #expect(queue.answer(9, opened: false) == [])
        #expect(queue.isEmpty)
    }
}
