import Foundation
import Testing
@testable import BrowserCore

/// The plain types under Plain's saved logins (docs/research/passwords-design.md, "Where a
/// password lives" and "Hygiene"): which addresses are a site, what names a login, and a
/// password that can't be printed.
struct PasswordSiteTests {
    private func key(_ address: String) -> String? {
        URL(string: address).flatMap(PasswordSite.init(url:))?.key
    }

    @Test func aSiteIsHTTPSHostAndPort() {
        #expect(key("https://example.com/login?next=1#top") == "https://example.com")
        #expect(key("https://Accounts.Example.COM/") == "https://accounts.example.com")
        #expect(key("https://example.com:443/") == "https://example.com")
        #expect(key("https://example.com:8443/") == "https://example.com:8443")
        #expect(key("https://192.168.1.1/") == "https://192.168.1.1")
        #expect(key("https://my_site.example.com/") == "https://my_site.example.com")
    }

    @Test func onlyHTTPSIsASite() {
        for address in ["http://example.com/", "ftp://example.com/", "about:blank", "data:text/html,x", "blob:https://example.com/1", "file:///etc/hosts", "plain-reader://article/1"] {
            #expect(key(address) == nil, "\(address)")
        }
        #expect(FixedChoices.passwordsNeedHTTPS)
    }

    @Test func subdomainsAndPortsAreDifferentSites() {
        #expect(FixedChoices.passwordsMatchExactSite)
        let sites = ["https://example.com", "https://www.example.com", "https://accounts.example.com", "https://example.com:8443", "https://example.co"]
            .compactMap { URL(string: $0).flatMap(PasswordSite.init(url:)) }
        #expect(Set(sites).count == 5)
    }

    @Test func aLookalikeIsNeverTheSameSite() {
        // A punycode twin of "example.com" and a digit swap: equal to nothing but themselves.
        let real = PasswordSite(url: URL(string: "https://example.com")!)
        #expect(real != URL(string: "https://xn--exmple-cua.com").flatMap(PasswordSite.init(url:)))
        #expect(real != PasswordSite(url: URL(string: "https://examp1e.com")!))
    }

    @Test func anInternationalHostIsKeptInItsASCIIForm() throws {
        let site = try #require(URL(string: "https://bücher.example/").flatMap(PasswordSite.init(url:)))
        #expect(site.host == "xn--bcher-kva.example")
        #expect(site.host.utf8.allSatisfy { $0 < 0x80 })
    }

    @Test func addressesItIsNotSureAboutAreNoSite() {
        // A user name in the address, a trailing dot (another origin to the web), an empty
        // label, a percent escape or a space in the host.
        for address in ["https://user@example.com/", "https://user:pass@example.com/", "https://example.com./", "https://a..b.com/", "https://exa%6Dple.com/", "https:///path", "https://"] {
            #expect(key(address) == nil, "\(address)")
        }
    }

    @Test func anIPv6HostKeepsItsBrackets() throws {
        let site = try #require(URL(string: "https://[2001:db8::1]:8443/").flatMap(PasswordSite.init(url:)))
        #expect(site.key == "https://[2001:db8::1]:8443")
        #expect(PasswordSite(key: site.key) == site)
        // A zone id is not a site.
        #expect(key("https://[fe80::1%25en0]/") == nil)
    }

    @Test func oneIPv6AddressIsOneSiteHoweverItIsWritten() {
        let spellings = ["https://[2001:db8::1]/", "https://[2001:0db8::1]/", "https://[2001:db8:0:0:0:0:0:1]/", "https://[2001:DB8::1]/"]
        #expect(Set(spellings.map(key)) == ["https://[2001:db8::1]"])
    }

    @Test func colonsAndHexAreNotAnAddress() {
        for address in ["https://[:::]/", "https://[dead:beef]/", "https://[1.2.3.4:5]/", "https://[::1/", "https://[]/"] {
            #expect(key(address) == nil, "\(address)")
        }
    }

    @Test func aPortThatIsNotAPortIsNoSite() {
        for address in ["https://example.com:0/", "https://example.com:65536/", "https://example.com:99999999999999999999/", "https://example.com:-1/", "https://example.com:8x/"] {
            #expect(key(address) == nil, "\(address)")
        }
        #expect(key("https://example.com:65535/") == "https://example.com:65535")
    }

    @Test func anEmptyUserNameInTheAddressIsStillAUserName() {
        #expect(key("https://@example.com/") == nil)
        #expect(key("https://:@example.com/") == nil)
    }

    @Test func aKeyComesBackAsTheSameSite() throws {
        for address in ["https://example.com", "https://example.com:8443", "https://xn--bcher-kva.example"] {
            let site = try #require(URL(string: address).flatMap(PasswordSite.init(url:)))
            #expect(PasswordSite(key: site.key) == site)
        }
    }

    @Test func onlyAKeyThisTypeMakesIsAKey() {
        for text in ["https://example.com/", "https://EXAMPLE.com", "https://example.com:443", "http://example.com", "example.com", "", "https://example.com/path"] {
            #expect(PasswordSite(key: text) == nil, "\(text)")
        }
    }
}

struct LoginIDTests {
    private let site = PasswordSite(url: URL(string: "https://example.com")!)!

    @Test func theAccountIsTheSiteAndTheUsername() throws {
        let id = try #require(LoginID(site: site, username: "ada@example.com"))
        #expect(id.account == "https://example.com\u{1F}ada@example.com")
        #expect(LoginID(account: id.account) == id)
    }

    @Test func anEmptyUsernameIsALogin() throws {
        let id = try #require(LoginID(site: site, username: ""))
        #expect(id.account == "https://example.com\u{1F}")
        #expect(LoginID(account: id.account) == id)
    }

    @Test func spacesAroundAUsernameAreNotPartOfIt() throws {
        #expect(LoginID(site: site, username: "  ada \u{A0}") == LoginID(site: site, username: "ada"))
        #expect(LoginID(site: site, username: "  ada ") != nil)
        // Inside, they are.
        #expect(LoginID(site: site, username: "ada lovelace")?.username == "ada lovelace")
    }

    @Test func caseIsKept() {
        #expect(LoginID(site: site, username: "Ada") != LoginID(site: site, username: "ada"))
    }

    @Test func aUsernameIsKeptScalarForScalar() throws {
        // "é" as one scalar and as "e" plus a combining accent: two logins. What is filled must
        // be what the site was given, and a site may tell the two apart.
        let composed = try #require(LoginID(site: site, username: "ren\u{E9}e"))
        let decomposed = try #require(LoginID(site: site, username: "rene\u{301}e"))
        #expect(composed != decomposed)
        #expect(Set([composed, decomposed]).count == 2)
        #expect(!composed.account.unicodeScalars.elementsEqual(decomposed.account.unicodeScalars))
        #expect(Array(LoginID(account: decomposed.account)!.username.unicodeScalars) == Array("rene\u{301}e".unicodeScalars))
    }

    @Test func aControlCharacterIsNoUsername() {
        for name in ["ada\u{1F}x", "ada\nx", "ada\tx", "ada\u{0}x", "ada\u{7F}", "ada\u{85}x", "ada\u{2028}x"] {
            #expect(LoginID(site: site, username: name) == nil)
        }
        // At the edges too: a tab or a line break is not a space to trim away.
        for name in ["\tada", "ada\n", "\u{2028}ada", "ada\r\n"] {
            #expect(LoginID(site: site, username: name) == nil)
        }
    }

    @Test func aDirectionOverrideIsNoUsername() {
        // "ada" then a right-to-left override: the offer would show the rest backwards.
        for name in ["ada\u{202E}moc.elpmaxe@", "\u{2066}ada", "ada\u{200F}", "ada\u{61C}x"] {
            #expect(LoginID(site: site, username: name) == nil)
        }
    }

    @Test func aUsernameThatStartsWithACombiningMarkStillSplits() throws {
        // Swift would join the mark to the separator and see no separator at all.
        let id = try #require(LoginID(site: site, username: "\u{301}x"))
        let back = try #require(LoginID(account: id.account))
        #expect(back == id)
        #expect(Array(back.username.unicodeScalars) == Array("\u{301}x".unicodeScalars))
    }

    @Test func aUsernamePastTheLimitIsRefusedNotCut() {
        let limit = FixedChoices.passwordsUsernameMaxBytes
        #expect(LoginID(site: site, username: String(repeating: "a", count: limit)) != nil)
        #expect(LoginID(site: site, username: String(repeating: "a", count: limit + 1)) == nil)
        // Bytes, not characters.
        #expect(LoginID(site: site, username: String(repeating: "é", count: limit / 2 + 1)) == nil)
    }

    @Test func anAccountThisTypeDidNotWriteIsNoLogin() {
        for account in ["", "https://example.com", "http://example.com\u{1F}ada", "https://example.com/\u{1F}ada", "https://example.com\u{1F}ada\u{1F}x", "https://example.com\u{1F} ada", "plain.autofill.address"] {
            #expect(LoginID(account: account) == nil, "\(account.debugDescription)")
        }
    }

    @Test func aUsernameThatLooksLikeASiteStaysAUsername() throws {
        // The first separator is the only one: nothing in a username can move the split.
        let id = try #require(LoginID(site: site, username: "https://evil.example"))
        #expect(LoginID(account: id.account)?.site == site)
        #expect(LoginID(account: id.account)?.username == "https://evil.example")
    }
}

struct SecretTextTests {
    @Test func itNeverPrints() {
        let secret = SecretText("correct horse battery staple")
        #expect("\(secret)" == "<secret>")
        #expect(String(describing: secret) == "<secret>")
        #expect(String(reflecting: secret) == "<secret>")
        var dumped = ""
        dump(secret, to: &dumped)
        #expect(!dumped.contains("correct"))
        #expect(Mirror(reflecting: secret).children.isEmpty)
        // Inside another value too.
        struct Holder { let secret: SecretText }
        var held = ""
        dump(Holder(secret: secret), to: &held)
        #expect(!held.contains("correct"))
        #expect(!"\(Holder(secret: secret))".contains("correct"))
        #expect(!"\([secret])".contains("correct"))
        #expect(!"\(Optional(secret) as Any)".contains("correct"))
    }

    @Test func itRevealsOnlyWhenAsked() {
        let secret = SecretText("pässwörd ✓")
        #expect(secret.reveal() == "pässwörd ✓")
        #expect(secret.byteCount == "pässwörd ✓".utf8.count)
        #expect(secret.withBytes { Array($0) } == Array("pässwörd ✓".utf8))
    }

    @Test func bytesThatAreNotTextRevealNothing() {
        #expect(SecretText(utf8: [0xFF, 0xFE, 0x41]).reveal() == nil)
    }

    @Test func aReadKeepsTheSecretAliveUntilItIsDone() {
        // The only reference is the temporary: the buffer must not be wiped under the read.
        for _ in 0..<200 {
            #expect(SecretText("correct horse battery staple").reveal() == "correct horse battery staple")
            #expect(SecretText("correct horse") == SecretText("correct horse"))
            #expect(SecretText("abc").withBytes { Array($0) } == [0x61, 0x62, 0x63])
        }
    }

    @Test func textIsToldFromBytesWithoutMakingAString() {
        #expect(SecretText("pässwörd ✓ 🔑").isValidUTF8)
        #expect(SecretText("").isValidUTF8)
        for bytes: [UInt8] in [[0xFF], [0xC3], [0xE2, 0x82], [0xC0, 0x80], [0xED, 0xA0, 0x80], [0x61, 0x80]] {
            #expect(!SecretText(utf8: bytes).isValidUTF8)
        }
    }

    @Test func equalityIsByBytes() {
        #expect(SecretText("abc") == SecretText("abc"))
        #expect(SecretText("abc") != SecretText("abd"))
        #expect(SecretText("abc") != SecretText("abcd"))
        #expect(SecretText("") == SecretText(utf8: [UInt8]()))
        #expect(SecretText("").isEmpty)
    }

    @Test func whatCanBeKept() {
        let limit = FixedChoices.passwordsPasswordMaxBytes
        #expect(!PasswordRules.canKeep(SecretText("")))
        #expect(PasswordRules.canKeep(SecretText("x")))
        #expect(PasswordRules.canKeep(SecretText(String(repeating: "x", count: limit))))
        #expect(!PasswordRules.canKeep(SecretText(String(repeating: "x", count: limit + 1))))
        // Bytes that are not text are no password.
        #expect(!PasswordRules.canKeep(SecretText(utf8: [0x61, 0xFF])))
    }
}

/// The device probe's words (docs/research/passwords-probe.md).
struct PasswordSaveProbeTests {
    @Test func aSaveThatReturnsSaysWhetherASheetTookOver() {
        #expect(PasswordSaveProbe.saveLine(error: nil, seconds: 2.34, wentInactive: true)
            == "save: returned without error after 2.3 s; Plain went inactive during the call (a system sheet took over)")
        #expect(PasswordSaveProbe.saveLine(error: nil, seconds: 0.02, wentInactive: false).contains("stayed active"))
    }

    @Test func anErrorIsShownAsItCameWithWhatItMostLikelyMeans() {
        let domain = "com.apple.AuthenticationServices.AuthorizationError"
        let line = PasswordSaveProbe.saveLine(error: (domain, 1001, "The operation couldn’t be completed."), seconds: 1, wentInactive: true)
        #expect(line.contains("ERROR \(domain) 1001"))
        #expect(line.contains("canceled"))
        #expect(PasswordSaveProbe.meaning(domain: domain, code: 1004).contains("refused"))
        #expect(PasswordSaveProbe.meaning(domain: domain, code: 1003).contains("AutoFill off"))
        #expect(PasswordSaveProbe.meaning(domain: domain, code: 4242).contains("4242"))
        #expect(PasswordSaveProbe.meaning(domain: "NSCocoaErrorDomain", code: 1001).contains("other error"))
    }

    @Test func theTestFormsSendNothingAnywhere() {
        let signIn = PasswordSaveProbe.page(.signIn)
        #expect(signIn.contains(#"action="about:blank""#))
        #expect(signIn.contains(#"autocomplete="current-password""#))
        let signUp = PasswordSaveProbe.page(.signUp)
        #expect(signUp.contains("event.preventDefault()"))
        #expect(signUp.components(separatedBy: #"autocomplete="new-password""#).count == 3)
        for page in [signIn, signUp] {
            // No address but the probe's own, and no value ever leaves a field for the report.
            #expect(!page.contains("http://") && !page.contains("fetch(") && !page.contains(".value"))
        }
        #expect(PasswordSaveProbe.host == "example.com" && PasswordSaveProbe.username == "plain-probe")
    }
}

/// The guard on a test build that sits on real data (`TestBuildGuard`).
struct TestBuildGuardTests {
    private let production = "dev.abrahamgonzalez.plainbrowser"
    private let both = ["Plain", "-PlainPasswordSaveProbe", "-PlainInMemoryStore"]

    private func launch(
        debug: Bool = true, simulator: Bool = false, bundle: String? = "dev.abrahamgonzalez.plainbrowser", _ arguments: [String],
        environment: [String: String] = [:]
    ) -> TestBuildGuard.Launch {
        TestBuildGuard.launch(isDebug: debug, isSimulator: simulator, bundleID: bundle, arguments: arguments, environment: environment)
    }

    @Test func aDebugBuildWithTheProductionIdRunsOnlyForTheProbeInMemory() {
        #expect(launch(both) == .probe)
        #expect(launch(both + ["-PlainIntroSeen", "YES"]) == .probe)
    }

    @Test func openedAnyOtherWayItStops() {
        // Its icon, a link, a notification, a background launch: no arguments at all.
        #expect(launch(["Plain"]) == .stopped)
        #expect(launch([]) == .stopped)
        // One of the two is not enough, in either order of asking.
        #expect(launch(["Plain", "-PlainPasswordSaveProbe"]) == .stopped)
        #expect(launch(["Plain", "-PlainInMemoryStore"]) == .stopped)
        // A store on disk that survives launches is not "in memory", even with the probe.
        #expect(launch(both + ["-PlainTestStore"]) == .stopped)
        #expect(launch(["Plain", "-PlainPasswordSaveProbe", "-PlainTestStore"]) == .stopped)
        // Near misses.
        #expect(launch(["Plain", "-plainpasswordsaveprobe", "-PlainInMemoryStore"]) == .stopped)
        #expect(launch(["Plain", "-PlainPasswordSaveProbe -PlainInMemoryStore"]) == .stopped)
    }

    @Test func releaseBuildsAreNeverGuarded() {
        // TestFlight and the App Store: the same bundle id, and the guard is not there.
        #expect(launch(debug: false, ["Plain"]) == .normal)
        #expect(launch(debug: false, both) == .normal)
        #expect(launch(debug: false, ["Plain"], environment: [TestBuildGuard.environmentOverride: "1"]) == .normal)
    }

    @Test func plainDevAndSimulatorsAreNotGuarded() {
        #expect(launch(bundle: "dev.abrahamgonzalez.plainbrowser.dev", ["Plain"]) == .normal)
        #expect(launch(simulator: true, ["Plain"]) == .normal)
        #expect(launch(bundle: nil, ["Plain"]) == .normal)
        #expect(launch(bundle: "dev.abrahamgonzalez.plainbrowser.uitests", ["Plain"]) == .normal)
    }

    @Test func theOverrideOnlyAddsTheGuard() {
        let on = [TestBuildGuard.environmentOverride: "1"]
        #expect(launch(simulator: true, ["Plain"], environment: on) == .stopped)
        #expect(launch(simulator: true, both, environment: on) == .probe)
        #expect(launch(bundle: "dev.abrahamgonzalez.plainbrowser.dev", ["Plain"], environment: on) == .stopped)
        // "0", or anything else, takes no guard away.
        #expect(launch(["Plain"], environment: [TestBuildGuard.environmentOverride: "0"]) == .stopped)
        #expect(launch(simulator: true, ["Plain"], environment: [TestBuildGuard.environmentOverride: "0"]) == .normal)
    }

    @Test func theExtensionsOfAGuardedBuildAreInert() {
        func inert(_ bundle: String?, debug: Bool = true, simulator: Bool = false) -> Bool {
            TestBuildGuard.extensionIsInert(isDebug: debug, isSimulator: simulator, bundleID: bundle, environment: [:])
        }
        for name in ["share", "notifications", "widgets"] {
            #expect(inert("\(production).\(name)"))
            // Plain Dev's, TestFlight's and a simulator's work as ever.
            #expect(!inert("\(production).dev.\(name)"))
            #expect(!inert("\(production).\(name)", debug: false))
            #expect(!inert("\(production).\(name)", simulator: true))
        }
        #expect(!inert(nil))
        #expect(!inert("share"))
    }
}
