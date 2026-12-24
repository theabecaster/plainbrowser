import BrowserCore
import Foundation
import Testing
@testable import FeatureUI
#if canImport(Vision)
import CoreImage
import Vision
#endif

@Suite struct PassportRulesTests {
    let dev = PassportEnvironment.dev
    let prod = PassportEnvironment.prod
    let k = "q83vEjRWeJCrze8SNFZ4kA"
    let n = "AAECAwQFBgcICQoLDA0ODw"

    // MARK: Handles (auth §6.4, rules 1 to 4)

    /// Return on Add a Friend's search: Find's rule (docs/ui-reference.md, "The Return key").
    @Test func searchReturn() {
        #expect(HandleRules.searchReturn("") == .nothing)
        #expect(HandleRules.searchReturn("  ") == .nothing)
        #expect(HandleRules.searchReturn("@Ben") == .search("ben"))
        #expect(HandleRules.searchReturn("12345") == .search("12345"))
        #expect(HandleRules.searchReturn("ab") == .explain(.tooShort))
        #expect(HandleRules.searchReturn("a-b") == .explain(.characters))
    }

    @Test func handleRules() {
        #expect(HandleRules.problem("abe") == nil)
        #expect(HandleRules.problem("a.b_c9") == nil)
        #expect(HandleRules.problem("ab") == .tooShort)
        #expect(HandleRules.problem(String(repeating: "a", count: 20)) == nil)
        #expect(HandleRules.problem(String(repeating: "a", count: 21)) == .tooLong)
        #expect(HandleRules.problem("Abe") == .characters)
        #expect(HandleRules.problem("a-be") == .characters)
        #expect(HandleRules.problem("josé") == .characters)
        #expect(HandleRules.problem(".abe") == .start)
        #expect(HandleRules.problem("_abe") == .start)
        #expect(HandleRules.problem("abe.") == .endDot)
        #expect(HandleRules.problem("a..be") == .doubleDot)
        #expect(HandleRules.problem("12345") == .digitsOnly)
        #expect(HandleRules.problem("abe_") == nil)
    }

    @Test func handleFieldNormalizes() {
        #expect(HandleRules.normalize("@Abe Gonzalez ") == "abegonzalez")
        #expect(HandleRules.normalize("@@a") == "a")
    }

    @Test func suggestionFromTheAppleName() {
        #expect(HandleRules.suggestion(givenName: "Abraham", familyName: "Gonzalez") == "abraham")
        #expect(HandleRules.suggestion(givenName: "Al", familyName: "Ng") == "al.ng")
        #expect(HandleRules.suggestion(givenName: "José", familyName: nil) == "jose")
        #expect(HandleRules.suggestion(givenName: nil, familyName: nil) == nil)
        #expect(HandleRules.suggestion(givenName: "王", familyName: "小明") == nil)
        #expect(HandleRules.suggestion(givenName: String(repeating: "a", count: 30), familyName: nil)?.count == 20)
    }

    // MARK: Invite codes (auth §6.3)

    @Test func inviteCodeNormalizes() {
        #expect(InviteCode.normalize("7kq2-m9xb-4t01") == "7KQ2M9XB4T01")
        #expect(InviteCode.normalize("IL0O 0000 0000") == "110000000000")
        #expect(InviteCode.normalize("7KQ2M9XB4T0U") == nil)
        #expect(InviteCode.normalize("7KQ2M9XB4T0") == nil)
        #expect(InviteCode.normalize("7KQ2M9XB4T012") == nil)
    }

    @Test func anInviteLinkOfThisBuildOnly() {
        // Codes are no longer needed; an old link still opens the Passport.
        #expect(PassportLink.parse(URL(string: "https://dev.plainbrowser.com/join#7KQ2M9XB4T01")!, environment: dev) == .invite("7KQ2M9XB4T01"))
        #expect(PassportLink.parse(URL(string: "https://evil.example/join#7KQ2M9XB4T01")!, environment: prod) == nil)
        #expect(PassportLink.parse(URL(string: "https://plainbrowser.com/join#7KQ2M9XB4T01")!, environment: dev) == nil)
        #expect(PassportLink.parse(URL(string: "https://plainbrowser.com/join#7KQ2M9XB4T01")!, environment: prod) == .invite("7KQ2M9XB4T01"))
    }

    @Test func emailTypoSuggestions() {
        #expect(EmailRules.suggestion(for: "ana@gmial.com") == "ana@gmail.com")
        #expect(EmailRules.suggestion(for: "ana@gmail.con") == "ana@gmail.com")
        #expect(EmailRules.suggestion(for: "Ana@hotmial.com") == "ana@hotmail.com")
        #expect(EmailRules.suggestion(for: "ana@icloud.co") == "ana@icloud.com")
        #expect(EmailRules.suggestion(for: "ana@gmail.com") == nil)
        #expect(EmailRules.suggestion(for: "ana@plainbrowser.com") == nil)
        #expect(EmailRules.suggestion(for: "ana@uol.com") == nil)
        #expect(EmailRules.suggestion(for: "@gmial.com") == nil)
    }

    // MARK: The code's grammar (share-profile §4)

    @Test func codeRoundTrips() {
        let code = PassportCode(handle: "ben", k: k, n: n)
        let web = code.webString(prod)
        #expect(web == "https://plainbrowser.com/@ben#k=\(k)&n=\(n)")
        #expect(PassportCode.parse(web, environment: prod) == code)
        #expect(PassportCode.parse("plainbrowser://add/ben#k=\(k)", environment: prod) == PassportCode(handle: "ben", k: k))
        #expect(PassportCode.parse("https://plainbrowser.com/@ben", environment: prod) == PassportCode(handle: "ben"))
        // The longest: 96 bytes in prod, 100 in dev.
        let long = PassportCode(handle: String(repeating: "a", count: 20), k: k, n: n)
        #expect(long.webString(prod).utf8.count == 96)
        #expect(long.webString(dev).utf8.count == 100)
        // `n` travels only beside `k`.
        #expect(PassportCode(handle: "ben", k: nil, n: n).n == nil)
    }

    @Test(arguments: [
        "http://plainbrowser.com/@ben",
        "https://PlainBrowser.com/@ben",
        "https://plainbrowser.com:443/@ben",
        "https://user@plainbrowser.com/@ben",
        "https://plainbrowser.com/@ben/",
        "https://plainbrowser.com/@ben?x=1",
        "https://plainbrowser.com/@Ben",
        "https://plainbrowser.com/@be",
        "https://plainbrowser.com/@.ben",
        "https://plainbrowser.com/@b..en",
        "https://plainbrowser.com/@ben.",
        "https://plainbrowser.com/@b%65n",
        "https://plainbrowser.com/@ben#",
        "https://plainbrowser.com/@ben#n=AAECAwQFBgcICQoLDA0ODw",
        "https://plainbrowser.com/@ben#k=q83vEjRWeJCrze8SNFZ4k",
        "https://plainbrowser.com/@ben#k=q83vEjRWeJCrze8SNFZ4kB",
        "https://plainbrowser.com/@ben#k=q83vEjRWeJCrze8SNFZ4kA&n=short",
        "https://plainbrowser.com/@ben#k=q83vEjRWeJCrze8SNFZ4kA&k=q83vEjRWeJCrze8SNFZ4kA",
        "https://plainbrowser.com/@ben#n=AAECAwQFBgcICQoLDA0ODw&k=q83vEjRWeJCrze8SNFZ4kA",
        "https://plainbrowser.com/@ben#k=q83vEjRWeJCrze8SNFZ4kA&n=AAECAwQFBgcICQoLDA0ODw&x=1",
        "https://plainbrowser.com/@ben#k=q83vEjRWeJCrze8SNFZ4kA#k=q83vEjRWeJCrze8SNFZ4kA",
        "https://dev.plainbrowser.com/@ben",
        "plainbrowser.dev://add/ben",
        "plainbrowser://add/ben/",
        "plainbrowser://join/ben",
        "https://plainbrowser.com/@ben ",
        "https://example.com/",
        "",
    ])
    func notAPlainCode(_ raw: String) {
        #expect(PassportCode.parse(raw, environment: prod) == nil)
    }

    @Test func linksDropTheOneTimeNumber() {
        let url = URL(string: "https://dev.plainbrowser.com/@ben#k=\(k)&n=\(n)")!
        #expect(PassportLink.parse(url, environment: dev) == .add(PassportCode(handle: "ben", k: k)))
        #expect(PassportLink.parse(URL(string: "plainbrowser.dev://add/ben")!, environment: dev) == .add(PassportCode(handle: "ben")))
        #expect(PassportLink.parse(URL(string: "plainbrowser.dev://join#7kq2m9xb4t01")!, environment: dev) == .invite("7KQ2M9XB4T01"))
        #expect(PassportLink.parse(URL(string: "https://dev.plainbrowser.com/join#nope")!, environment: dev) == nil)
        #expect(PassportLink.parse(URL(string: "https://dev.plainbrowser.com/get")!, environment: dev) == nil)
        #expect(PassportLink.parse(URL(string: "https://plainbrowser.com/@ben")!, environment: dev) == nil)
    }

    // MARK: The card's words

    @Test func cardText() {
        #expect(PassportCardText.number(4213) == "No. 004213")
        #expect(PassportCardText.number(1_234_567) == "No. 1234567")
        let utc = TimeZone(identifier: "UTC")!
        let date = Date(timeIntervalSince1970: 1_796_378_400)
        #expect(PassportCardText.memberSince(date, locale: Locale(identifier: "en_US"), timeZone: utc) == "Member since December 2026")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        let later = date.addingTimeInterval(8 * 24 * 3600)
        #expect(PassportCardText.footerDate(later, now: date, locale: Locale(identifier: "en_US"), calendar: calendar) == "on December 12")
        #expect(PassportCardText.footerDate(date.addingTimeInterval(3600), now: date, locale: Locale(identifier: "en_US"), calendar: calendar).hasPrefix("today at "))
    }

    // MARK: The QR (share-profile §4, "Rendering")

    #if canImport(CoreImage)
    @Test func codeIsVersion8AtItsLongest() throws {
        let long = PassportCode(handle: String(repeating: "a", count: 20), k: k, n: n).webString(dev)
        let matrix = try #require(PassportQR.matrix(for: long))
        #expect(matrix.count == 49)
        #expect(matrix.allSatisfy { $0.count == 49 })
        // A finder pattern's corner.
        #expect(matrix[0][0])
    }

    @Test func wholePixelsAndAFourModuleQuietZone() throws {
        let string = PassportCode(handle: "ben", k: k, n: n).webString(prod)
        for side in [570, 342, 627, 436] {
            let rendered = try #require(PassportQR.render(string, sidePixels: side))
            #expect(rendered.modulePixels == side / (rendered.modules + 8))
            #expect(rendered.image.width == rendered.sidePixels)
            #expect(rendered.image.height == rendered.sidePixels)
            #expect(rendered.sidePixels <= side)
        }
        #expect(PassportQR.render(string, sidePixels: 20) == nil)
    }

    #if canImport(Vision)
    @Test func everyHandleLengthDecodesBack() throws {
        for length in [3, 7, 12, 20] {
            for withN in [true, false] {
                let code = PassportCode(handle: String(repeating: "h", count: length), k: k, n: withN ? n : nil)
                let string = code.webString(dev)
                let rendered = try #require(PassportQR.render(string, sidePixels: 513))
                #expect(try Self.decodeQR(rendered.image) == string)
            }
        }
    }

    /// Reads a QR back. The iOS simulator gives Vision no inference context ("Could not create
    /// inference context" on every test Mac, 2026-12-06; on the CPU it finds nothing), so there
    /// Core Image's detector reads it. The app itself scans with AVFoundation, not Vision.
    private static func decodeQR(_ image: CGImage) throws -> String? {
        #if targetEnvironment(simulator)
        let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
        return (detector?.features(in: CIImage(cgImage: image)).first as? CIQRCodeFeature)?.messageString
        #else
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        try VNImageRequestHandler(cgImage: image).perform([request])
        return request.results?.first?.payloadStringValue
        #endif
    }
    #endif
    #endif
}

extension PassportQR.Rendered: Equatable {
    public static func == (a: Self, b: Self) -> Bool { a.image === b.image }
}

/// The Passport's environment follows the engine's server, and the dev sign-in's account name.
@Suite struct PassportEnvironmentTests {
    @Test func aDebugBuildOfTheReleaseIDIsDev() throws {
        // Tests are Debug builds: the engine talks to dev whatever the bundle id, and so do the
        // Passport's relying party, links and test sign-in.
        #if DEBUG
        #expect(PassportEnvironment.current(bundle: .main).isDev)
        #endif
        #expect(PassportEnvironment.dev.isDev)
        #expect(!PassportEnvironment.prod.isDev)
    }

    @Test @MainActor func developmentAccountName() {
        // The server's dev names are [a-z0-9_]{1,40}: the default and a picked name both fit.
        #expect(PassportFlow.developmentAccountName(arguments: ["Plain"]) == "tester")
        #expect(PassportFlow.developmentAccountName(arguments: ["Plain", "-PlainDevAccount"]) == "tester")
        #expect(PassportFlow.developmentAccountName(arguments: ["Plain", "-PlainDevAccount", ""]) == "tester")
        #expect(PassportFlow.developmentAccountName(arguments: ["Plain", "-PlainDevAccount", "walk1"]) == "walk1")
        #expect(PassportFlow.developmentAccountName(arguments: ["Plain", "-PlainDevAccount", "Walk2"]) == "walk2")
    }
}
