@testable import BrowserCore
import CryptoKit
import Foundation
import Testing

@Suite struct PublicSuffixListTests {
    /// The official cases (https://github.com/publicsuffix/list/blob/main/tests/test_psl.txt) that
    /// apply to a host already lowercased and in ASCII: listed and unlisted suffixes, wildcards,
    /// exceptions and IDN. The leading-dot and null cases are the "nasty hosts" test below. The
    /// IDN ones go through `URL` first, as a page's host does.
    @Test(arguments: [
        ("example.com", "example.com"), ("b.example.com", "example.com"), ("a.b.example.com", "example.com"),
        ("com", nil),
        // An unlisted top-level domain: the implicit `*` rule.
        ("example", nil), ("example.example", "example.example"), ("b.example.example", "example.example"),
        ("a.b.example.example", "example.example"),
        // One- and two-label rules.
        ("biz", nil), ("domain.biz", "domain.biz"), ("b.domain.biz", "domain.biz"), ("a.b.domain.biz", "domain.biz"),
        ("uk.com", nil), ("example.uk.com", "example.uk.com"), ("b.example.uk.com", "example.uk.com"),
        ("a.b.example.uk.com", "example.uk.com"), ("test.ac", "test.ac"),
        // A top-level domain with only a wildcard rule.
        ("mm", nil), ("c.mm", nil), ("b.c.mm", "b.c.mm"), ("a.b.c.mm", "b.c.mm"),
        // More complex rules.
        ("jp", nil), ("test.jp", "test.jp"), ("www.test.jp", "test.jp"), ("ac.jp", nil), ("test.ac.jp", "test.ac.jp"),
        ("www.test.ac.jp", "test.ac.jp"), ("kyoto.jp", nil), ("test.kyoto.jp", "test.kyoto.jp"), ("ide.kyoto.jp", nil),
        ("b.ide.kyoto.jp", "b.ide.kyoto.jp"), ("a.b.ide.kyoto.jp", "b.ide.kyoto.jp"),
        // Wildcards with exceptions.
        ("c.kobe.jp", nil), ("b.c.kobe.jp", "b.c.kobe.jp"), ("a.b.c.kobe.jp", "b.c.kobe.jp"),
        ("city.kobe.jp", "city.kobe.jp"), ("www.city.kobe.jp", "city.kobe.jp"),
        ("ck", nil), ("test.ck", nil), ("b.test.ck", "b.test.ck"), ("a.b.test.ck", "b.test.ck"), ("www.ck", "www.ck"),
        ("www.www.ck", "www.ck"),
        // US k12.
        ("us", nil), ("test.us", "test.us"), ("www.test.us", "test.us"), ("ak.us", nil), ("test.ak.us", "test.ak.us"),
        ("www.test.ak.us", "test.ak.us"), ("k12.ak.us", nil), ("test.k12.ak.us", "test.k12.ak.us"),
        ("www.test.k12.ak.us", "test.k12.ak.us"),
        // IDN labels, written in Unicode and in punycode.
        ("食狮.com.cn", "食狮.com.cn"), ("食狮.公司.cn", "食狮.公司.cn"), ("www.食狮.公司.cn", "食狮.公司.cn"),
        ("shishi.公司.cn", "shishi.公司.cn"), ("公司.cn", nil), ("食狮.中国", "食狮.中国"), ("www.食狮.中国", "食狮.中国"),
        ("shishi.中国", "shishi.中国"), ("中国", nil),
        ("xn--85x722f.com.cn", "xn--85x722f.com.cn"), ("xn--85x722f.xn--55qx5d.cn", "xn--85x722f.xn--55qx5d.cn"),
        ("www.xn--85x722f.xn--55qx5d.cn", "xn--85x722f.xn--55qx5d.cn"), ("shishi.xn--55qx5d.cn", "shishi.xn--55qx5d.cn"),
        ("xn--55qx5d.cn", nil), ("xn--85x722f.xn--fiqs8s", "xn--85x722f.xn--fiqs8s"),
        ("www.xn--85x722f.xn--fiqs8s", "xn--85x722f.xn--fiqs8s"), ("shishi.xn--fiqs8s", "shishi.xn--fiqs8s"), ("xn--fiqs8s", nil),
    ] as [(String, String?)])
    func officialCases(host: String, registrable: String?) {
        #expect(PublicSuffixList.shared.registrableDomain(of: ascii(host)).map(String.init) == registrable.map(ascii))
    }

    /// The private section: each of these hosts is a site of its own, not its platform's.
    @Test(arguments: [
        ("alice.github.io", "alice.github.io"), ("github.io", nil), ("www.alice.github.io", "alice.github.io"),
        ("foo.blogspot.com", "foo.blogspot.com"), ("app.vercel.app", "app.vercel.app"),
        ("bucket.s3.amazonaws.com", "bucket.s3.amazonaws.com"), ("machine.tail1234.ts.net", "tail1234.ts.net"),
    ] as [(String, String?)])
    func privateSection(host: String, registrable: String?) {
        #expect(PublicSuffixList.shared.registrableDomain(of: host).map(String.init) == registrable)
    }

    @Test func publicSuffixFollowsTheAlgorithm() {
        let list = PublicSuffixList.shared
        #expect(list.publicSuffix(of: "www.example.co.uk") == "co.uk")
        // An unknown top-level domain is its own suffix (the implicit `*`).
        #expect(list.publicSuffix(of: "a.b.notatld") == "notatld")
        // Wildcard: any label under `ck`; exception: `www.ck` is registrable.
        #expect(list.publicSuffix(of: "a.b.test.ck") == "test.ck")
        #expect(list.publicSuffix(of: "www.ck") == "ck")
    }

    /// Only the implicit `*` matched: the top-level domain is not in the list.
    @Test func unlistedSuffixesAreFlagged() throws {
        let list = PublicSuffixList.shared
        #expect(try #require(list.match("payroll.corp")).isListed == false)
        #expect(try #require(list.match("a.b.notatld")).isListed == false)
        #expect(try #require(list.match("example.com")).isListed)
        #expect(try #require(list.match("a.b.test.ck")).isListed)
        #expect(try #require(list.match("www.ck")).isListed)
        #expect(try #require(list.match("alice.github.io")).isListed)
    }

    /// A wildcard rule's label is the host's own: `*.run.app` swallows `abc` into `abc.run.app`.
    @Test func wildcardMatchesAreFlagged() throws {
        let list = PublicSuffixList.shared
        let wild = try #require(list.match("app.a3f9c0e1b2d4f6a8.run.app"))
        #expect(wild.suffix == "a3f9c0e1b2d4f6a8.run.app")
        #expect(wild.isWildcard)
        #expect(try #require(list.match("b.test.ck")).isWildcard)
        #expect(try #require(list.match("www.ck")).isWildcard == false)
        #expect(try #require(list.match("alice.github.io")).isWildcard == false)
        #expect(try #require(list.match("github.io")).isWildcard == false)
    }

    @Test(arguments: ["", ".", ".com", ".example.com", "example..com", "example.com.", "..", "a."])
    func nastyHostsHaveNoDomain(host: String) {
        #expect(PublicSuffixList.shared.registrableDomain(of: host) == nil)
    }

    /// The bundled list is exactly the generated one: its rule count and the SHA-256 of its text
    /// are pinned here. tools/psl/generate.sh prints both; a refresh updates them on purpose.
    @Test func bundledListIsThePinnedOne() {
        #expect(PublicSuffixList.version == "2026-11-28_07-14-22_UTC")
        #expect(PublicSuffixList.shared.count == 10_509)
        #expect(PublicSuffixList.source.split(separator: "\n").count == 10_509)
        let digest = SHA256.hash(data: Data(PublicSuffixList.source.utf8)).map { String(format: "%02x", $0) }.joined()
        #expect(digest == "f31721061797b10222f800bacd1b65b287ecbd8b9a364f5fa979b2e1926d5873")
        #expect(PublicSuffixList.source.split(separator: "\n").allSatisfy { line in
            line.utf8.allSatisfy { $0 < 0x80 } && line == line.lowercased()
        })
    }

    /// A host the way a page's URL gives it: lowercase, internationalised labels in punycode.
    private func ascii(_ host: String) -> String {
        URL(string: "https://\(host)/")?.host(percentEncoded: false) ?? host
    }
}
