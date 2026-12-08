@testable import BrowserCore
import Foundation
import Testing

/// The address pill's split of a host into its site (the registrable domain) and what stands
/// before it. A wrong site is a spoofing risk: "evil.co.uk" must never read "co.uk", and
/// "apple.com.evil.example" must read as evil's.
struct HostDisplayTests {
    private func parts(_ host: String) -> (String, String, Bool) {
        let parts = HostDisplay.split(host)
        return (parts.subdomain, parts.site, parts.isRegistrable)
    }

    @Test(arguments: [
        ("apple.com", "", "apple.com"),
        ("developer.apple.com", "developer.", "apple.com"),
        ("www.apple.com", "", "apple.com"),
        ("www.developer.apple.com", "developer.", "apple.com"),
        ("m.wikipedia.org", "m.", "wikipedia.org"),
        ("en.m.wikipedia.org", "en.m.", "wikipedia.org"),
        ("a.b.c.d.example.org", "a.b.c.d.", "example.org"),
        // Only a leading "www." goes: one inside the name is part of it.
        ("shop.www.example.com", "shop.www.", "example.com"),
        ("www.www.example.com", "www.", "example.com"),
        ("example.com.", "", "example.com."),
        ("developer.apple.com.", "developer.", "apple.com."),
        ("Developer.Apple.COM", "developer.", "apple.com"),
    ])
    func plainNames(host: String, subdomain: String, site: String) {
        #expect(parts(host) == (subdomain, site, true), "\(host)")
    }

    @Test(arguments: [
        ("bbc.co.uk", "", "bbc.co.uk"),
        ("news.bbc.co.uk", "news.", "bbc.co.uk"),
        ("evil.co.uk", "", "evil.co.uk"),
        ("www.evil.co.uk", "", "evil.co.uk"),
        ("shop.example.com.au", "shop.", "example.com.au"),
        ("a.example.co.jp", "a.", "example.co.jp"),
        ("x.y.pref.aichi.jp", "x.y.", "pref.aichi.jp"),
        // Wildcard rules: "*.ck" makes every "<name>.ck" a suffix; "!www.ck" is the exception.
        ("shop.example.co.ck", "shop.", "example.co.ck"),
        ("www.ck", "", "www.ck"),
        ("a.www.ck", "a.", "www.ck"),
        ("a.b.city.kawasaki.jp", "a.b.", "city.kawasaki.jp"),
        ("a.b.c.kawasaki.jp", "a.", "b.c.kawasaki.jp"),
        // Private suffixes: each name under them is someone else's site.
        ("alice.github.io", "", "alice.github.io"),
        ("blog.alice.github.io", "blog.", "alice.github.io"),
        ("bucket.s3.amazonaws.com", "", "bucket.s3.amazonaws.com"),
        ("myshop.myshopify.com", "", "myshop.myshopify.com"),
        ("project.pages.dev", "", "project.pages.dev"),
    ])
    func manyPartSuffixes(host: String, subdomain: String, site: String) {
        #expect(parts(host) == (subdomain, site, true), "\(host)")
    }

    /// "www." stays when it is the registered name itself: dropped, the pill would name a
    /// suffix anyone can register under.
    @Test func wwwIsKeptWhenItIsTheSite() {
        #expect(parts("www.co.uk") == ("", "www.co.uk", true))
        #expect(parts("www.github.io") == ("", "www.github.io", true))
        #expect(parts("www.com") == ("", "www.com", true))
        #expect(parts("a.www.github.io") == ("a.", "www.github.io", true))
    }

    /// What an attacker controls is the subdomain, never the site.
    @Test(arguments: [
        ("apple.com.evil.example.com", "apple.com.evil.", "example.com"),
        ("accounts.google.com.signin.attacker.co.uk", "accounts.google.com.signin.", "attacker.co.uk"),
        ("www.paypal.com.secure-login.badsite.net", "paypal.com.secure-login.", "badsite.net"),
        ("apple.com.alice.github.io", "apple.com.", "alice.github.io"),
        ("com.com.com.evil.org", "com.com.com.", "evil.org"),
        ("co.uk.evil.org", "co.uk.", "evil.org"),
    ])
    func attackHosts(host: String, subdomain: String, site: String) {
        #expect(parts(host) == (subdomain, site, true), "\(host)")
    }

    /// International names arrive in their ASCII form (`URL.host()`); the list's own
    /// international rules match in that form.
    @Test func internationalNames() {
        #expect(parts("xn--bcher-kva.de") == ("", "xn--bcher-kva.de", true))
        #expect(parts("shop.xn--bcher-kva.de") == ("shop.", "xn--bcher-kva.de", true))
        // 公司.cn is a suffix: "a.b.公司.cn" is b's.
        #expect(parts("a.b.xn--55qx5d.cn") == ("a.", "b.xn--55qx5d.cn", true))
        // 中国 as a top-level name.
        #expect(parts("www.example.xn--fiqs8s") == ("", "example.xn--fiqs8s", true))
    }

    /// No known site: shown whole (less a leading "www."), cut at the head when it must be.
    @Test(arguments: [
        ("localhost", "localhost"),
        ("www.localhost", "localhost"),
        ("127.0.0.1", "127.0.0.1"),
        ("192.168.1.159", "192.168.1.159"),
        ("0x7f.1", "0x7f.1"),
        ("[::1]", "[::1]"),
        ("[2001:db8::1]", "[2001:db8::1]"),
        ("printer.lan", "printer.lan"),
        ("nas.home.arpa.internal", "nas.home.arpa.internal"),
        ("longwalk.example", "longwalk.example"),
        // A suffix itself is no one's site.
        ("github.io", "github.io"),
        ("co.uk", "co.uk"),
        ("com", "com"),
        ("www", "www"),
        ("www.", "www."),
        ("", ""),
        (".", "."),
        ("a..com", "a..com"),
        (".com", ".com"),
        // Not in plain ASCII form: never split (a percent-encoded label would hide the tenant).
        ("alice.%67ithub.io", "alice.%67ithub.io"),
        ("alice.github%2eio.evil.com", "alice.github%2eio.evil.com"),
        ("bücher.example.com", "bücher.example.com"),
        ("a b.example.com", "a b.example.com"),
        ("user@example.com", "user@example.com"),
    ])
    func hostsWithoutASite(host: String, shown: String) {
        #expect(parts(host) == ("", shown, false), "\(host)")
    }

    /// An IP address under a real ending is a name like any other ("1.2.3.4.nip.io").
    @Test func anAddressInsideAName() {
        #expect(parts("host-name.127.0.0.1.nip.io") == ("host-name.127.0.0.1.", "nip.io", true))
    }

    @Test func theRulesAreSortedAndFound() {
        for rule in ["com", "co.uk", "*.ck", "!www.ck", "github.io", "xn--55qx5d.cn", "!city.kawasaki.jp", "zw"] {
            #expect(PublicSuffixList.contains(rule), "\(rule)")
        }
        for rule in ["", "c", "co.u", "o.uk", "apple.com", "*", "!", "\n", "com\n", "zzzzzz", " "] {
            #expect(!PublicSuffixList.contains(rule), "\(rule.debugDescription)")
        }
        // Every line is where the search looks for it.
        var lines = 0
        var last: [UInt8] = []
        PublicSuffixRules.text.withUTF8Buffer { text in
            for line in text.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false) {
                lines += 1
                let bytes = Array(line)
                #expect(last.lexicographicallyPrecedes(bytes), "sorted at line \(lines)")
                last = bytes
                if lines % 97 == 0 { #expect(PublicSuffixList.contains(String(decoding: bytes, as: UTF8.self))) }
            }
        }
        #expect(lines > 9000)
    }

    @Test func aNameLongerThanDNSAllowsIsNotSplit() {
        let long = String(repeating: "a.", count: 130) + "example.com"
        #expect(parts(long) == ("", long, false))
    }

    /// The host as `URL` gives it, port and user left out.
    @Test func hostsFromURLs() throws {
        for (address, subdomain, site) in [
            ("https://user:pw@developer.apple.com:8443/a?b#c", "developer.", "apple.com"),
            ("https://apple.com@evil.co.uk/login", "", "evil.co.uk"),
            ("https://DEVELOPER.APPLE.COM/", "developer.", "apple.com"),
        ] {
            let host = try #require(URL(string: address)?.host())
            #expect(parts(host) == (subdomain, site, true), "\(address)")
        }
    }

    /// The pill's host for a URL (`HostDisplay.host(of:)`), then its split: always ASCII, never
    /// decoded to Unicode, so a look-alike name ("аpple.com" in Cyrillic) reads as its `xn--` form.
    /// Old-style labels (valid only under the server's NFKC rule of before 2026-12-08), labels that
    /// are not Punycode at all, and names mixing them with valid labels show exactly as they are;
    /// a URL Foundation made from Unicode text shows the ASCII form WebKit loads, never its escapes
    /// decoded by hand. Columns: the URL's text, the host shown, its subdomain and site.
    @Test(arguments: [
        // Valid international names, in their ASCII form.
        ("https://xn--bcher-kva.de/", "xn--bcher-kva.de", "", "xn--bcher-kva.de"),
        ("https://shop.xn--bcher-kva.de/", "shop.xn--bcher-kva.de", "shop.", "xn--bcher-kva.de"),
        // Whole-script and mixed-script look-alikes of apple.com: never shown in Cyrillic.
        ("https://xn--80ak6aa92e.com/", "xn--80ak6aa92e.com", "", "xn--80ak6aa92e.com"),
        ("https://xn--pple-43d.com/", "xn--pple-43d.com", "", "xn--pple-43d.com"),
        ("https://apple.com.xn--pple-43d.com/", "apple.com.xn--pple-43d.com", "apple.com.", "xn--pple-43d.com"),
        // Old-style labels: Cherokee small a (UTS 46 maps it to the capital), a leading combining
        // mark, a bidi mix. Shown as they are.
        ("https://xn--kz9a.com/", "xn--kz9a.com", "", "xn--kz9a.com"),
        ("https://xn--a-wbb.com/", "xn--a-wbb.com", "", "xn--a-wbb.com"),
        ("https://www.xn--a-0hc.com/", "www.xn--a-0hc.com", "", "xn--a-0hc.com"),
        // Not Punycode at all: still the name's own ASCII.
        ("https://xn--a.com/", "xn--a.com", "", "xn--a.com"),
        ("https://xn--zzzzzzzzzzzzzz.com/", "xn--zzzzzzzzzzzzzz.com", "", "xn--zzzzzzzzzzzzzz.com"),
        // Mixed: a valid label, an old-style one and an invalid one in one name.
        ("https://xn--bcher-kva.xn--kz9a.com/", "xn--bcher-kva.xn--kz9a.com", "xn--bcher-kva.", "xn--kz9a.com"),
        ("https://xn--kz9a.xn--a.co.uk/", "xn--kz9a.xn--a.co.uk", "xn--kz9a.", "xn--a.co.uk"),
        // Upper case, as a link may spell it.
        ("https://XN--BCHER-KVA.DE/", "XN--BCHER-KVA.DE", "", "xn--bcher-kva.de"),
        // Made from Unicode text: the ASCII form, as WebKit will load it.
        ("https://bücher.de/", "xn--bcher-kva.de", "", "xn--bcher-kva.de"),
        ("https://аpple.com/", "xn--pple-43d.com", "", "xn--pple-43d.com"),
        ("https://www.Bücher.de/", "www.xn--bcher-kva.de", "", "xn--bcher-kva.de"),
        ("https://ꭰ.com/", "xn--58d.com", "", "xn--58d.com"),
    ])
    func internationalHostsShowInASCII(url: String, host: String, subdomain: String, site: String) throws {
        let address = try #require(URL(string: url))
        let shown = try #require(HostDisplay.host(of: address))
        #expect(shown == host, "\(url)")
        #expect(shown.unicodeScalars.allSatisfy(\.isASCII), "\(url)")
        #expect(parts(shown) == (subdomain, site, true), "\(url)")
    }

    /// Escapes the pill never decodes: an escaped ASCII character names another host ("exa%2Emple"
    /// unescaped is "exa.mple"), and escapes typed by hand decode to raw Unicode. Both are shown
    /// whole, as escapes, and never split (no site is vouched for).
    @Test(arguments: [
        ("https://exa%2Emple.com/", "exa%2Emple.com"),
        ("https://b%C3%BCcher.de/", "b%C3%BCcher.de"),
        ("https://%D0%B0pple.com/", "%D0%B0pple.com"),
    ])
    func escapesStayEscaped(url: String, host: String) throws {
        let address = try #require(URL(string: url))
        let shown = try #require(HostDisplay.host(of: address))
        #expect(shown == host, "\(url)")
        #expect(parts(shown) == ("", host, false), "\(url)")
    }

    @Test func noHostShowsNone() {
        #expect(HostDisplay.host(of: URL(string: "about:blank")!) == nil)
        #expect(HostDisplay.host(of: URL(string: "file:///tmp/a.html")!) == nil)
    }

    @Test func answersAreKept() {
        #expect(HostDisplay.parts(of: "developer.apple.com") == HostDisplay.parts(of: "developer.apple.com"))
        #expect(HostDisplay.parts(of: "developer.apple.com").whole == "developer.apple.com")
    }
}
