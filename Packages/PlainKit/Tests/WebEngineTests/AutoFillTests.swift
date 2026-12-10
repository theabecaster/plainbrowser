#if canImport(UIKit)
import BrowserCore
import Foundation
import Testing
import UIKit
import WebKit
@testable import WebEngine

/// AutoFill in the engine (docs/decisions.md, "AutoFill"): the page's script describes and fills,
/// the engine decides. Pages come from the local server; cards need HTTPS, so tests that fill one
/// say the loopback server counts (`autoFillTrustsLoopback`), and one test checks that it doesn't
/// otherwise. Test card numbers only.
@Suite(.serialized) @MainActor
struct AutoFillEngineTests {
    static let address = AutoFillAddress(
        givenName: "Ada", familyName: "Lovelace", line1: "1 Infinite Loop", line2: "Suite 4", city: "Cupertino",
        state: "CA", postalCode: "95014", country: "US", phone: "(408) 555-0100", email: "ada@example.com"
    )
    static let card = PaymentCard(number: "4242424242424242", expiryMonth: 3, expiryYear: 2029, holderName: "Ada Lovelace")

    nonisolated static let checkout = Pages.page(title: "Checkout", body: """
        <form id=f method=post action='/b'>
          <input id=email autocomplete=email>
          <input id=first autocomplete=given-name>
          <input id=last autocomplete=family-name>
          <input id=street autocomplete=address-line1>
          <input id=city autocomplete=address-level2>
          <select id=state autocomplete=address-level1><option value="">State</option><option value=NY>New York</option><option value=CA>California</option></select>
          <input id=zip autocomplete=postal-code>
          <input id=number autocomplete=cc-number>
          <input id=exp autocomplete=cc-exp placeholder="MM / YY">
          <select id=month autocomplete=cc-exp-month><option value="">Month</option><option value=1>01 - January</option><option value=2>02 - February</option><option value=3>03 - March</option></select>
          <input id=cvc autocomplete=cc-csc>
          <button id=pay>Pay</button>
        </form>
        <script>
          window.events = [];
          for (const type of ['input', 'change', 'keydown', 'keyup'])
            document.addEventListener(type, (e) => window.events.push(type + ':' + e.target.id), true);
          // A controlled input, as React keeps one: its own copy of the value, updated on `input`.
          const input = document.getElementById('first');
          const native = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value');
          let tracked = '';
          Object.defineProperty(input, 'value', {
            get() { return native.get.call(this); },
            set(v) { tracked = v; native.set.call(this, v); },
          });
          input.addEventListener('input', () => {
            const now = native.get.call(input);
            if (now !== tracked) { tracked = now; window.frameworkSaw = now; }
          });
        </script>
        """)

    /// Every way a page hides a field it wants filled unseen, and one field in plain sight.
    nonisolated static let trap = Pages.page(title: "Trap", body: """
        <form id=f>
          <input id=seen autocomplete=name>
          <input id=none autocomplete=email style="display:none">
          <input id=invisible autocomplete=tel style="visibility:hidden">
          <input id=clear autocomplete=address-line1 style="opacity:0">
          <div style="opacity:0.05"><input id=faint autocomplete=address-level2></div>
          <input id=away autocomplete=postal-code style="position:absolute;left:-9999px">
          <input id=tiny autocomplete=address-line2 style="width:1px;height:1px;border:0;padding:0">
          <div style="width:0;height:0;overflow:hidden"><input id=boxed autocomplete=organization></div>
          <div style="height:20px;overflow:hidden;position:relative"><input id=clipped autocomplete=country-name style="position:absolute;top:60px"></div>
          <input id=hid type=hidden autocomplete=family-name>
          <input id=aria autocomplete=given-name aria-hidden=true>
          <div style="position:relative"><input id=covered autocomplete=address-level1>
            <div style="position:absolute;inset:0;background:white"></div></div>
          <input id=readonly autocomplete=tel-national readonly>
        </form>
        """)

    nonisolated static let cardFrame = Pages.page(title: "Card", body: """
        <form><input id=number autocomplete=cc-number><input id=exp autocomplete=cc-exp><input id=cvc autocomplete=cc-csc>
        <input id=street autocomplete=address-line1></form>
        """)

    @Sendable nonisolated static func route(_ request: TestServer.Request) -> TestServer.Response {
        let path = request.path.split(separator: "?").first.map(String.init) ?? request.path
        switch path {
        case "/checkout": return .html(checkout)
        case "/reveal":
            // The card number, the name on card and Pay close under it, then a long page.
            return .html(Pages.page(title: "Reveal", body: """
                <div style="height:100px"></div>
                <form style="margin:0"><input id=number autocomplete=cc-number style="display:block;height:30px;margin:0 0 10px">
                <input id=name autocomplete=cc-name style="display:block;height:30px;margin:0 0 10px">
                <button id=pay style="display:block;height:40px;margin:0">Pay</button></form>
                <div style="height:3000px"></div>
                """))
        case "/trap": return .html(trap)
        case "/card-frame": return .html(cardFrame)
        case "/number-frame": return .html(Pages.page(title: "N", body: "<input id=number autocomplete=cc-number>"))
        case "/expiry-frame": return .html(Pages.page(title: "E", body: "<input id=exp autocomplete=cc-exp>"))
        case "/shop":
            // The shop's own page with a payment provider's frame from another origin.
            return .html(Pages.page(title: "Shop", body: """
                <form><input id=name autocomplete=cc-name><input id=street autocomplete=address-line1></form>
                <iframe id=pay style="width:300px;height:120px"></iframe>
                <script>document.getElementById('pay').src = location.origin.replace('127.0.0.1', 'localhost') + '/card-frame';</script>
                """))
        case "/overlay":
            // A frame from another site laid transparent over the shop's own card field.
            return .html(Pages.page(title: "Overlay", body: """
                <div style="position:relative;height:120px"><input id=own autocomplete=cc-number style="width:300px;height:40px">
                <iframe id=pay style="position:absolute;left:0;top:0;width:300px;height:120px;opacity:0;border:0"></iframe></div>
                <script>document.getElementById('pay').src = location.origin.replace('127.0.0.1', 'localhost') + '/card-frame';</script>
                """))
        case "/split":
            return .html(Pages.page(title: "Split", body: """
                <iframe id=a style="width:300px;height:60px"></iframe><iframe id=b style="width:300px;height:60px"></iframe>
                <script>
                  const other = location.origin.replace('127.0.0.1', 'localhost');
                  document.getElementById('a').src = other + '/number-frame';
                  document.getElementById('b').src = other + '/expiry-frame';
                </script>
                """))
        case "/far":
            // Fields parked where the user never looked: far down a page made tall, and off to the side.
            return .html(Pages.page(title: "Far", body: """
                <form><input id=seen autocomplete=name>
                <input id=far autocomplete=email style="position:absolute;top:5000px">
                <input id=side autocomplete=tel style="position:absolute;left:3000px;top:0"></form>
                """))
        case "/spa":
            return .html(Pages.page(title: "SPA", body: """
                <div id=root><input id=number placeholder="Card number"><input id=exp placeholder="MM / YY">
                <input id=cvc placeholder="CVC"><div role=button id=pay>Pay</div></div>
                <script>document.getElementById('pay').onclick = () => { document.getElementById('root').innerHTML = '<p>Thanks</p>'; };</script>
                """))
        case "/many":
            let fields = (0..<200).map { "<label>Field \($0)<input name='f\($0)'></label>" }.joined()
            return .html(Pages.page(title: "Many", body: "<form><input id=number autocomplete=cc-number>\(fields)</form>"))
        default: return Pages.route(request)
        }
    }

    private func open(_ path: String, in harness: Harness, isPrivate: Bool = false, trusted: Bool = true) async throws -> Tab {
        harness.pool.autoFillTrustsLoopback = trusted
        let tab = harness.pool.makeTab(isPrivate: isPrivate)
        harness.pool.attach(tab, to: harness.container)
        try await harness.load(path, in: tab)
        return tab
    }

    @discardableResult
    private func page(_ script: String, in harness: Harness, tab: Tab, frame: WKFrameInfo? = nil) async throws -> Any? {
        let webView = try #require(harness.pool.existingWebView(for: tab))
        return try await webView.callAsyncJavaScript(script, in: frame, contentWorld: .page)
    }

    /// Focuses a field and waits for the engine to have read its form.
    private func focus(_ id: String, in harness: Harness, tab: Tab, frame: WKFrameInfo? = nil) async throws -> AutoFillOffer? {
        // Every focus is a new snapshot with its own key: the engine has read this one when the
        // active form is no longer the one from before.
        func current() -> String? {
            harness.pool.slot(for: tab)?.autoFill.active.map { $0.known.document + "/" + $0.known.key }
        }
        let before = current()
        let moved = try await page(
            "const el = document.getElementById('\(id)'); if (document.activeElement === el) return false; el.focus(); return true",
            in: harness, tab: tab, frame: frame
        ) as? Bool ?? true
        // Already there (a fill moved the keyboard to it): the engine reads that focus on its own.
        guard moved else {
            try await Task.sleep(for: .milliseconds(200))
            return tab.autoFillOffer
        }
        try await waitUntil("focus on \(id)") {
            guard let now = current() else { return false }
            return now != before
        }
        return tab.autoFillOffer
    }

    private func values(_ ids: [String], in harness: Harness, tab: Tab, frame: WKFrameInfo? = nil) async throws -> [String] {
        let list = ids.map { "'\($0)'" }.joined(separator: ",")
        let result = try await page("return [\(list)].map(id => document.getElementById(id).value)", in: harness, tab: tab, frame: frame)
        return result as? [String] ?? []
    }

    /// The frame of another origin, once its script announced its fields.
    private func frames(in harness: Harness, tab: Tab, count: Int = 1) async throws -> [SlotAutoFill.Known] {
        try await waitUntil("frames") { (harness.pool.slot(for: tab)?.autoFill.frames.count ?? 0) >= count }
        return Array(try #require(harness.pool.slot(for: tab)).autoFill.frames.values)
    }

    // MARK: Offers

    @Test func aRecognizedFieldGetsAnOfferAndLosesItOnBlur() async throws {
        let harness = try await Harness(route: Self.route)
        defer { harness.cleanUp() }
        let tab = try await open("/checkout", in: harness)
        #expect(tab.autoFillOffer == nil)
        let offer = try #require(try await focus("first", in: harness, tab: tab))
        #expect(offer.group == .address && offer.frameSite == nil)
        #expect(try await focus("number", in: harness, tab: tab)?.group == .card)
        // The security code is recognized and never offered.
        #expect(try await focus("cvc", in: harness, tab: tab) == nil)
        _ = try await focus("first", in: harness, tab: tab)
        try await page("document.activeElement.blur()", in: harness, tab: tab)
        try await waitUntil("blur") { tab.autoFillOffer == nil }
        #expect(harness.host.autoFillOffers.last == .some(nil))
    }

    /// The bar over the keyboard covers the name on card, and moving the page that clears it
    /// would leave Pay under the bar: the reveal clears Pay too (it fits with the focused field).
    @Test func theRevealClearsTheNextFieldAndTheFormsPayButton() async throws {
        let harness = try await Harness(route: Self.route)
        defer { harness.cleanUp() }
        let tab = try await open("/reveal", in: harness, trusted: true)
        let offer = try #require(try await focus("number", in: harness, tab: tab))
        #expect(offer.group == .card)
        let scrollView = try #require(harness.pool.scrollView(for: tab))
        // A reveal measured while WebKit still zooms or scrolls to the focused field answers nil
        // ("ask again", as the shell does): measure again until one is answered. On a 3-core
        // runner the first one came during that settling (CI, 2026-12-10).
        var band = AutoFillRevealBand(bottom: 0, keyboard: 0)
        var measured: (lift: CGFloat, pay: Double, bar: Double)?
        try await waitUntilAsync("a reveal for the settled field") {
            // In the document's coordinates: the visible bottom, the name's and Pay's bottoms.
            let rects = try #require(try await page("""
                const r = (id) => document.getElementById(id).getBoundingClientRect().bottom + scrollY;
                return [scrollY + innerHeight, r('name'), r('pay')]
                """, in: harness, tab: tab) as? [Double])
            let (viewBottom, nameBottom, payBottom) = (rects[0], rects[1], rects[2])
            // The bar (with its gap) from 10 px above the name's bottom down to the keyboard.
            let barTop = nameBottom - 10
            let zoom = scrollView.zoomScale
            let before = scrollView.contentOffset.y
            band = AutoFillRevealBand(bottom: barTop * zoom, keyboard: viewBottom * zoom)
            guard let target = await tab.autoFillRevealOffset(for: offer, band: band) else { return false }
            measured = ((target - before) / zoom, payBottom, barTop)
            return true
        }
        let (lift, payBottom, barTop) = try #require(measured)
        #expect(abs(lift - (payBottom - barTop)) < 1.5, "moved \(lift), Pay's bottom \(payBottom), bar \(barTop)")
        // A field that lost the focus moves nothing, and neither does an older offer.
        try await page("document.activeElement.blur()", in: harness, tab: tab)
        #expect(await tab.autoFillRevealOffset(for: offer, band: band) == nil)
        let name = try #require(try await focus("name", in: harness, tab: tab))
        #expect(await tab.autoFillRevealOffset(for: offer, band: band) == nil)
        #expect(await tab.autoFillRevealOffset(for: name, band: band) != nil)
    }

    @Test func typingPutsTheOfferAwayAndAnEmptyFieldBringsItBack() async throws {
        let harness = try await Harness(route: Self.route)
        defer { harness.cleanUp() }
        let tab = try await open("/checkout", in: harness)
        let offer = try await focus("first", in: harness, tab: tab)
        let type = "const el = document.getElementById('first'); el.value = text; el.dispatchEvent(new Event('input', { bubbles: true }));"
        let webView = try #require(harness.pool.existingWebView(for: tab))
        _ = try await webView.callAsyncJavaScript(type, arguments: ["text": "A"], contentWorld: .page)
        try await waitUntil("typed") { tab.autoFillOffer == nil }
        _ = try await webView.callAsyncJavaScript(type, arguments: ["text": ""], contentWorld: .page)
        try await waitUntil("emptied") { tab.autoFillOffer == offer }
    }

    @Test func cardsAreOfferedOnlyOverHTTPS() async throws {
        let harness = try await Harness(route: Self.route)
        defer { harness.cleanUp() }
        // The local server is plain HTTP: without the test's say-so a card is never offered there,
        // and a fill asked for anyway does nothing. An address still is.
        let tab = try await open("/checkout", in: harness, trusted: false)
        #expect(try await focus("number", in: harness, tab: tab) == nil)
        let forged = AutoFillOffer(id: harness.pool.slot(for: tab)!.autoFill.serial, group: .card, frameSite: nil)
        #expect(await tab.fill(.card(Self.card), for: forged) == .nothing)
        #expect(try await values(["number", "exp"], in: harness, tab: tab) == ["", ""])
        #expect(try await focus("first", in: harness, tab: tab)?.group == .address)
    }

    // MARK: Fill

    @Test func oneTapFillsTheAddressAndThePageHearsIt() async throws {
        let harness = try await Harness(route: Self.route)
        defer { harness.cleanUp() }
        let tab = try await open("/checkout", in: harness)
        let offer = try #require(try await focus("first", in: harness, tab: tab))
        let outcome = await tab.fill(.address(Self.address), for: offer)
        #expect(outcome.filled == 7)
        #expect(try await values(["email", "first", "last", "street", "city", "state", "zip"], in: harness, tab: tab)
            == ["ada@example.com", "Ada", "Lovelace", "1 Infinite Loop", "Cupertino", "CA", "95014"])
        // Nothing of the card moved.
        #expect(try await values(["number", "exp", "cvc"], in: harness, tab: tab) == ["", "", ""])
        // A framework that keeps its own copy of the value saw the change.
        #expect(try await page("return window.frameworkSaw", in: harness, tab: tab) as? String == "Ada")
        let events = try #require(try await page("return window.events", in: harness, tab: tab) as? [String])
        for expected in ["keydown:first", "input:first", "keyup:first", "change:first", "input:state", "change:state"] {
            #expect(events.contains(expected), "\(expected)")
        }
        // WebKit's own filled state (the content world's AutoFill configuration).
        let webView = try #require(harness.pool.existingWebView(for: tab))
        let tinted = try await webView.callAsyncJavaScript(
            "return document.getElementById('first').autofilled === true", contentWorld: AutoFillScripts.world
        ) as? Bool
        #expect(tinted == true)
    }

    @Test func aCardFillsWithoutItsCodeAndTheKeyboardGoesToTheCode() async throws {
        let harness = try await Harness(route: Self.route)
        defer { harness.cleanUp() }
        let tab = try await open("/checkout", in: harness)
        let offer = try #require(try await focus("number", in: harness, tab: tab))
        let outcome = await tab.fill(.card(Self.card), for: offer)
        #expect(outcome.filled == 3 && outcome.movedToSecurityCode)
        #expect(try await values(["number", "exp", "month", "cvc"], in: harness, tab: tab) == ["4242424242424242", "03/29", "3", ""])
        #expect(try await page("return document.activeElement.id", in: harness, tab: tab) as? String == "cvc")
        #expect(try await values(["first", "street"], in: harness, tab: tab) == ["", ""])
    }

    @Test func aFieldNobodyCanSeeGetsNothing() async throws {
        let harness = try await Harness(route: Self.route)
        defer { harness.cleanUp() }
        let tab = try await open("/trap", in: harness)
        let offer = try #require(try await focus("seen", in: harness, tab: tab))
        let full = AutoFillAddress(
            givenName: "Ada", familyName: "Lovelace", organization: "Analytical Engines", line1: "1 Infinite Loop",
            line2: "Suite 4", city: "Cupertino", state: "CA", postalCode: "95014", country: "US",
            phone: "(408) 555-0100", email: "ada@example.com"
        )
        let outcome = await tab.fill(.address(full), for: offer)
        #expect(outcome.filled == 1)
        let ids = ["seen", "none", "invisible", "clear", "faint", "away", "tiny", "boxed", "clipped", "hid", "aria", "covered", "readonly"]
        let filled = try await values(ids, in: harness, tab: tab)
        #expect(filled == ["Ada Lovelace"] + Array(repeating: "", count: ids.count - 1), "\(zip(ids, filled).map { "\($0)=\($1)" })")
    }

    @Test func aFieldFarFromTheFocusedOneGetsNothing() async throws {
        let harness = try await Harness(route: Self.route)
        defer { harness.cleanUp() }
        let tab = try await open("/far", in: harness)
        let offer = try #require(try await focus("seen", in: harness, tab: tab))
        #expect(await tab.fill(.address(Self.address), for: offer).filled == 1)
        #expect(try await values(["far", "side"], in: harness, tab: tab) == ["", ""])
    }

    @Test func aFieldThatChangedItsWordsAfterTheOfferGetsNothing() async throws {
        let harness = try await Harness(route: Self.route)
        defer { harness.cleanUp() }
        let tab = try await open("/checkout", in: harness)
        let offer = try #require(try await focus("number", in: harness, tab: tab))
        // The page turns the expiry field into something else while the user confirms.
        try await page("const el = document.getElementById('exp'); el.setAttribute('autocomplete', 'off'); el.name = 'coupon'", in: harness, tab: tab)
        let outcome = await tab.fill(.card(Self.card), for: offer)
        #expect(outcome.filled == 2)
        #expect(try await values(["number", "exp", "month"], in: harness, tab: tab) == ["4242424242424242", "", "3"])
        // And a focused field that changed takes the whole fill down.
        let again = try await open("/checkout", in: harness)
        let second = try #require(try await focus("number", in: harness, tab: again))
        try await page("document.getElementById('number').setAttribute('autocomplete', 'off')", in: harness, tab: again)
        #expect(await again.fill(.card(Self.card), for: second) == .nothing)
    }

    @Test func anOfferDiesWithItsPage() async throws {
        let harness = try await Harness(route: Self.route)
        defer { harness.cleanUp() }
        let tab = try await open("/checkout", in: harness)
        let offer = try #require(try await focus("first", in: harness, tab: tab))
        try await harness.load("/checkout", in: tab)
        #expect(tab.autoFillOffer == nil)
        #expect(await tab.fill(.address(Self.address), for: offer) == .nothing)
        #expect(try await values(["first"], in: harness, tab: tab) == [""])
        // And a fill for a focus that is no longer the current one.
        let first = try #require(try await focus("first", in: harness, tab: tab))
        _ = try await focus("number", in: harness, tab: tab)
        #expect(await tab.fill(.address(Self.address), for: first) == .nothing)
    }

    // MARK: Frames of another site

    @Test func aProvidersFrameGetsACardAndNamesItsSite() async throws {
        let harness = try await Harness(route: Self.route)
        defer { harness.cleanUp() }
        let tab = try await open("/shop", in: harness)
        let frame = try #require(try await frames(in: harness, tab: tab).first).frame
        let offer = try #require(try await focus("number", in: harness, tab: tab, frame: frame))
        #expect(offer.group == .card)
        #expect(offer.frameSite == "localhost")
        let outcome = await tab.fill(.card(Self.card), for: offer)
        #expect(outcome.filled == 2 && outcome.movedToSecurityCode)
        #expect(try await values(["number", "exp", "cvc", "street"], in: harness, tab: tab, frame: frame) == ["4242424242424242", "03/29", "", ""])
        // The fill never crosses to the shop's own origin.
        #expect(try await values(["name", "street"], in: harness, tab: tab) == ["", ""])
        // An address is never offered inside another site's frame.
        #expect(try await focus("street", in: harness, tab: tab, frame: frame) == nil)
    }

    @Test func aFrameNobodyCanSeeIsOfferedNothing() async throws {
        let harness = try await Harness(route: Self.route)
        defer { harness.cleanUp() }
        // The transparent frame takes the tap meant for the shop's field under it: the card
        // would go to the frame's site. Nothing is offered there, and a fill asked for is refused.
        let tab = try await open("/overlay", in: harness)
        let frame = try #require(try await frames(in: harness, tab: tab).first).frame
        #expect(try await focus("number", in: harness, tab: tab, frame: frame) == nil)
        let forged = AutoFillOffer(id: harness.pool.slot(for: tab)!.autoFill.serial, group: .card, frameSite: "localhost")
        #expect(await tab.fill(.card(Self.card), for: forged) == .nothing)
        #expect(try await values(["number"], in: harness, tab: tab, frame: frame) == [""])
        // The same frame made visible is offered the card, and loses it when hidden again
        // between the offer and the fill.
        try await page("document.getElementById('pay').style.opacity = 1", in: harness, tab: tab)
        try await page("document.activeElement.blur()", in: harness, tab: tab, frame: frame)
        let offer = try #require(try await focus("number", in: harness, tab: tab, frame: frame))
        try await page("document.getElementById('pay').style.opacity = 0", in: harness, tab: tab)
        #expect(await tab.fill(.card(Self.card), for: offer) == .nothing)
        #expect(try await values(["number"], in: harness, tab: tab, frame: frame) == [""])
    }

    @Test func aCardPickedInOneFrameFillsItsSiblingsOfTheSameOrigin() async throws {
        let harness = try await Harness(route: Self.route)
        defer { harness.cleanUp() }
        let tab = try await open("/split", in: harness)
        let known = try await frames(in: harness, tab: tab, count: 2)
        let number = try #require(known.first { $0.form.fields.first?.id == "number" }).frame
        let expiry = try #require(known.first { $0.form.fields.first?.id == "exp" }).frame
        let offer = try #require(try await focus("number", in: harness, tab: tab, frame: number))
        let outcome = await tab.fill(.card(Self.card), for: offer)
        #expect(outcome.filled == 2)
        #expect(try await values(["number"], in: harness, tab: tab, frame: number) == ["4242424242424242"])
        #expect(try await values(["exp"], in: harness, tab: tab, frame: expiry) == ["03/29"])
    }

    // MARK: A sent form

    private func type(_ pairs: [(String, String)], in harness: Harness, tab: Tab) async throws {
        for (id, text) in pairs {
            _ = try await focus(id, in: harness, tab: tab)
            let webView = try #require(harness.pool.existingWebView(for: tab))
            _ = try await webView.callAsyncJavaScript(
                "const el = document.getElementById(id); el.value = text; el.dispatchEvent(new Event('input', { bubbles: true }));",
                arguments: ["id": id, "text": text], contentWorld: .page
            )
        }
        // The engine's pick of fields reaches the script after the focus.
        try await Task.sleep(for: .milliseconds(150))
    }

    @Test func aSentFormOffersTheCardWithoutItsCodeOnceThePageMovedOn() async throws {
        let harness = try await Harness(route: Self.route)
        defer { harness.cleanUp() }
        let tab = try await open("/checkout", in: harness)
        try await type([("number", "4242 4242 4242 4242"), ("exp", "03 / 29"), ("cvc", "123"), ("first", "Ada"),
                        ("last", "Lovelace"), ("street", "1 Infinite Loop"), ("city", "Cupertino"), ("zip", "95014")], in: harness, tab: tab)
        #expect(harness.host.sentCaptures.isEmpty)
        try await page("document.getElementById('pay').click()", in: harness, tab: tab)
        try await waitUntil("sent") { harness.host.sentCaptures.count == 2 }
        let card = try #require(harness.host.sentCaptures.compactMap { capture -> PaymentCard? in
            if case .card(let card) = capture { return card } else { return nil }
        }.first)
        #expect(card.number == "4242424242424242" && card.expiryMonth == 3 && card.expiryYear == 2029)
        let address = try #require(harness.host.sentCaptures.compactMap { capture -> AutoFillAddress? in
            if case .address(let address) = capture { return address } else { return nil }
        }.first)
        #expect(address.givenName == "Ada" && address.line1 == "1 Infinite Loop" && address.postalCode == "95014")
        // The code never left the page: nothing the engine holds has it.
        let known = try #require(harness.pool.slot(for: tab)).autoFill.known
        #expect(!known.contains { $0.form.form.fields.contains { $0.value == "123" } })
    }

    @Test func aFormSentByScriptOffersOnceItsFieldsAreGone() async throws {
        let harness = try await Harness(route: Self.route)
        defer { harness.cleanUp() }
        let tab = try await open("/spa", in: harness)
        try await type([("number", "5555 5555 5555 4444"), ("exp", "11 / 30"), ("cvc", "999")], in: harness, tab: tab)
        try await page("document.getElementById('pay').click()", in: harness, tab: tab)
        try await waitUntil("sent") { !harness.host.sentCaptures.isEmpty }
        guard case .card(let card) = try #require(harness.host.sentCaptures.first) else { Issue.record("no card"); return }
        #expect(card.lastFour == "4444" && card.expiryMonth == 11)
    }

    @Test func whatPlainFilledIsNotOfferedBack() async throws {
        let harness = try await Harness(route: Self.route)
        defer { harness.cleanUp() }
        let tab = try await open("/checkout", in: harness)
        let offer = try #require(try await focus("number", in: harness, tab: tab))
        _ = await tab.fill(.card(Self.card), for: offer)
        try await type([("cvc", "123")], in: harness, tab: tab)
        try await page("document.getElementById('pay').click()", in: harness, tab: tab)
        try await waitUntil("page b") { tab.url?.path() == "/b" }
        try await Task.sleep(for: .milliseconds(300))
        #expect(harness.host.sentCaptures.isEmpty)
    }

    @Test func aPrivateTabFillsAndNeverReportsWhatWasSent() async throws {
        let harness = try await Harness(route: Self.route)
        defer { harness.cleanUp() }
        let tab = try await open("/checkout", in: harness, isPrivate: true)
        try await type([("number", "4242 4242 4242 4242"), ("exp", "03 / 29"), ("street", "1 Infinite Loop"),
                        ("city", "Cupertino"), ("zip", "95014")], in: harness, tab: tab)
        // The private script has no part that reports: nothing was marked for it.
        let webView = try #require(harness.pool.existingWebView(for: tab))
        #expect(AutoFillScripts.source(captures: false).contains("const CAPTURES = false"))
        let offer = try #require(try await focus("first", in: harness, tab: tab))
        #expect(await tab.fill(.address(Self.address), for: offer).filled > 0)
        try await page("document.getElementById('pay').click()", in: harness, tab: tab)
        try await waitUntil("page b") { webView.url?.path() == "/b" }
        try await Task.sleep(for: .milliseconds(300))
        #expect(harness.host.sentCaptures.isEmpty)
    }

    // MARK: Cost

    @Test func describingALargeFormIsCheap() async throws {
        let harness = try await Harness(route: Self.route)
        defer { harness.cleanUp() }
        let tab = try await open("/many", in: harness)
        var samples: [Duration] = []
        for _ in 0..<5 {
            try await page("document.activeElement.blur()", in: harness, tab: tab)
            let start = ContinuousClock.now
            _ = try await focus("number", in: harness, tab: tab)
            samples.append(ContinuousClock.now - start)
        }
        report("autofill focus-to-offer, 201-field form (80 read): \(describe(samples))")
        // Only the fields around the focused one are read.
        #expect(try #require(harness.pool.slot(for: tab)).autoFill.active?.known.form.fields.count == FixedChoices.autoFillFieldsRead)
    }
}

/// The detection corpus (Fixtures/AutoFill): forms in the shape real checkouts have, each field
/// marked with what the classifier must answer. Measures accuracy and holds two lines: no field
/// that must be left alone is ever classified, and at least 95% of the rest are right.
@Suite(.serialized) @MainActor
struct AutoFillCorpusTests {
    nonisolated static let fixtures = [
        "shopify-checkout", "woocommerce-checkout", "marketplace-address", "marketplace-card", "card-element-frame",
        "hosted-field-number", "hosted-field-expiry", "hosted-field-cvv", "airline-payment-de", "react-formless",
        "legacy-split-card", "spanish-shipping", "french-payment", "negative-login", "negative-search-contact",
        "newsletter",
    ]

    @Sendable nonisolated static func route(_ request: TestServer.Request) -> TestServer.Response {
        guard request.path.hasPrefix("/fixture/"),
              let url = Bundle.module.url(
                forResource: String(request.path.dropFirst(9)), withExtension: "html", subdirectory: "Fixtures/AutoFill"
              ), let html = try? String(contentsOf: url, encoding: .utf8) else { return .notFound }
        return .html(html)
    }

    @Test func theCorpus() async throws {
        let harness = try await Harness(route: Self.route)
        defer { harness.cleanUp() }
        harness.pool.autoFillTrustsLoopback = true
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        var right = 0, total = 0, falsePositives: [String] = [], misses: [String] = []
        for name in Self.fixtures {
            try await harness.load("/fixture/\(name)", in: tab)
            let webView = try #require(harness.pool.existingWebView(for: tab))
            let expected = try #require(try await webView.callAsyncJavaScript("""
                return [...document.querySelectorAll('[data-expect]')].map((el) =>
                  [el.getAttribute('name') || '', el.id, el.getAttribute('placeholder') || '', el.dataset.expect]);
                """, contentWorld: .page) as? [[String]])
            #expect(!expected.isEmpty, "\(name)")
            let before = harness.pool.slot(for: tab)?.autoFill.serial ?? 0
            _ = try await webView.callAsyncJavaScript("""
                const skip = ['hidden', 'password', 'checkbox', 'radio', 'submit', 'search'];
                [...document.querySelectorAll('input,select,textarea')].find((el) => !skip.includes(el.type)).focus();
                """, contentWorld: .page)
            try await waitUntil("focus in \(name)") {
                guard let state = harness.pool.slot(for: tab)?.autoFill else { return false }
                return state.serial > before && state.active != nil
            }
            let form = try #require(harness.pool.slot(for: tab)?.autoFill.active).known.form
            for entry in expected {
                let field = form.fields.first { $0.name == entry[0] && $0.id == entry[1] && $0.placeholder == entry[2] }
                let answer = field.flatMap { form.matches[$0.index]?.kind.rawValue } ?? "-"
                total += 1
                if answer == entry[3] {
                    right += 1
                } else {
                    let line = "\(name): \(entry[0].isEmpty ? entry[2] : entry[0]) expected \(entry[3]), got \(answer)"
                    misses.append(line)
                    if entry[3] == "-" { falsePositives.append(line) }
                }
            }
        }
        let accuracy = Double(right) / Double(max(total, 1))
        report("autofill corpus: \(right)/\(total) fields right (\(String(format: "%.1f", accuracy * 100))%), \(Self.fixtures.count) forms")
        for miss in misses { report("autofill corpus miss: \(miss)") }
        #expect(falsePositives.isEmpty, "classified a field that must be left alone: \(falsePositives)")
        #expect(accuracy >= 0.95, "\(misses)")
    }
}
#endif
