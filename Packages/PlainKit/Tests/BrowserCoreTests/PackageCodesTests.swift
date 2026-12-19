import BrowserCore
import Foundation
import Testing

/// Plain's own tracking-code rules (docs/research/tracking-codes.md §2.3): real-shaped codes per
/// carrier, valid and one digit off, and the negatives that hurt (phones, orders, IBANs, cards,
/// dates).
@Suite struct PackageCodesTests {
    private func keys(_ text: String, apple: [PackageAppleMatch] = []) -> [String] {
        PackageCodes.recognize(text, apple: apple).map(\.key)
    }

    @Test func strongFormsAnywhere() {
        let cases: [(String, PackageCarrier)] = [
            ("1Z999AA10123456784", .ups),
            ("1Z5R89390357567127", .ups),
            ("9400111201080805483016", .usps),
            ("9205590164917312751089", .usps),
            ("RB123456785US", .usps),
            ("EE123456785ES", .correos),
            ("CP123456785MX", .correosMX),
            ("RR123456785GB", .post("GB")),
            ("TBA123456789012", .amazon),
            ("PQ4F6P0703673180128001A", .correos),
        ]
        for (code, carrier) in cases {
            let found = PackageCodes.recognize("Here it is: \(code) thanks")
            #expect(found.map(\.key) == [code], "\(code)")
            #expect(found.first?.carrier == carrier, "\(code)")
            #expect(found.first?.isStrong == true)
        }
    }

    @Test func oneDigitOffIsNotACode() {
        // A letter in the check place of a UPS code is never its digit (G would count as 8).
        for code in ["1Z999AA10123456785", "1Z999AA1012345678G", "9400111201080805483017", "RB123456784US"] {
            #expect(keys("Here it is: \(code)").isEmpty, "\(code)")
        }
    }

    @Test func spacedAndLowercaseCodesKeepOneKey() {
        let found = PackageCodes.recognize("ups: 1z 999 aa1 01 2345 6784.")
        #expect(found.map(\.key) == ["1Z999AA10123456784"])
        #expect(found.first?.written == "1z 999 aa1 01 2345 6784")
        #expect(keys("9400 1112 0108 0805 4830 16") == ["9400111201080805483016"])
    }

    @Test func unknownPostsAreLeftAlone() {
        // A valid S10 check from a post whose page Plain doesn't have.
        #expect(keys("RB123456785JP").isEmpty)
    }

    @Test func weakFormsNeedAppleAndACueWord() {
        let text = "Tracking: 986578788855"
        let range = (text as NSString).range(of: "986578788855")
        let apple = [PackageAppleMatch(range: range, carrier: "FedEx", number: "986578788855")]
        #expect(keys(text).isEmpty, "no agreement")
        #expect(keys(text, apple: apple) == ["986578788855"])
        #expect(keys("Call 986578788855", apple: apple).isEmpty, "no cue word")
        #expect(PackageCodes.needsAgreement(text))
        #expect(!PackageCodes.needsAgreement("Call 986578788855"))
        #expect(PackageCodes.recognize(text, apple: apple).first?.carrier == .fedex)
    }

    @Test func appleChoosesAmongWeakCarriersOnlyWhenItFits() {
        let text = "DHL tracking 3318810025"
        let range = (text as NSString).range(of: "3318810025")
        let apple = [PackageAppleMatch(range: range, carrier: "UPS", number: "3318810025")]
        #expect(PackageCodes.recognize(text, apple: apple).first?.carrier == .dhl)
    }

    @Test func negativesThatHurt() {
        let texts = [
            "Call me at +34 612 345 678 or 612345678",
            "My number is (415) 555-0132, order #1123456789",
            "IBAN ES91 2100 0418 4502 0005 1332",
            "Card 4111 1111 1111 1111 exp 12/29",
            "See you 2026-12-18 at 10:30",
            "Pedido 4024007198964",
            "Tracking order 1234567890123456",
        ]
        for text in texts { #expect(keys(text).isEmpty, "\(text)") }
    }

    @Test func linksKeepTheirCodes() {
        let text = "https://www.ups.com/track?tracknum=1Z999AA10123456784"
        let link = NSRange(location: 0, length: (text as NSString).length)
        #expect(PackageCodes.recognize(text, excluding: [link]).isEmpty)
    }

    @Test func trackingURLsAreTheCarriersOwn() {
        #expect(PackageCarrier.ups.trackingURL(for: "1Z999AA10123456784")?.absoluteString == "https://www.ups.com/track?tracknum=1Z999AA10123456784")
        #expect(PackageCarrier.estafeta.trackingURL(for: "ABC") == nil)
        #expect(PackageCarrier.estafeta.trackingPage?.host() == "www.estafeta.com")
        #expect(PackageCarrier.ups.trackingURL(for: "1Z&x=1") == nil, "only letters and digits go into an address")
        for id in ["ups", "usps", "fedex", "dhl", "amazon", "correos", "canadaPost", "post(GB)", "post(DE)", "post(FR)"] {
            let url = PackageCarrier(rawValue: id).trackingURL(for: "AB123")
            #expect(url?.scheme == "https", "\(id)")
            #expect(url?.host()?.contains("apple") == false)
        }
    }

    @Test func indexableTakesWeakFormsWithACue() {
        #expect(PackageCodes.indexable("Tracking: 986578788855").map(\.key) == ["986578788855"])
        #expect(PackageCodes.indexable("Order 986578788855").isEmpty)
        #expect(PackageCodes.indexable("1Z999AA10123456784").map(\.key) == ["1Z999AA10123456784"])
    }

    @Test func prefilterSkipsShortTexts() {
        #expect(!PackageCodes.mightContain("hello 12345"))
        #expect(PackageCodes.mightContain("RB123456785US"))
    }

    @Test func shortened() {
        #expect(PackageCode.shortened("1Z999AA10123456784") == "1Z99…6784")
        #expect(PackageCode.shortened("RB123456785US") == "RB12…85US")
        #expect(PackageCode.shortened("TBA12345") == "TBA12345")
    }

    // MARK: A message that is only a code (packages-polish)

    @Test func aMessageThatIsOnlyACodeIsTheCode() {
        for text in ["1Z999AA10123456784", "  1Z999AA10123456784\n", "\n1z 999 aa1 01 2345 6784 ", "RR123456785GB"] {
            let codes = PackageCodes.recognize(text)
            #expect(PackageCodes.codeOnly(text, codes: codes)?.key == codes.first?.key, "\(text)")
            #expect(PackageCodes.codeOnly(text, codes: codes) != nil, "\(text)")
        }
    }

    @Test func anyOtherWordKeepsTheTextBubble() {
        for text in ["Tracking: 1Z999AA10123456784", "1Z999AA10123456784 thanks", "1Z999AA10123456784.", "1Z999AA10123456784 RR123456785GB", "hello"] {
            #expect(PackageCodes.codeOnly(text, codes: PackageCodes.recognize(text)) == nil, "\(text)")
        }
        // A weak code with no agreement is no code, so the message stays text.
        #expect(PackageCodes.codeOnly("986578788855", codes: PackageCodes.recognize("986578788855")) == nil)
    }

    // MARK: A code added by hand (packages-polish)

    @Test func typedStrongCodesKeepTheirCarrier() {
        let cases: [(String, PackageCarrier, String)] = [
            ("1Z999AA10123456784", .ups, "1Z999AA10123456784"),
            (" 1z 999 aa1 01 2345 6784 ", .ups, "1Z999AA10123456784"),
            ("9400 1112 0108 0805 4830 16", .usps, "9400111201080805483016"),
            ("rr123456785gb", .post("GB"), "RR123456785GB"),
            ("Your UPS package 1Z5R89390357567127 is on its way", .ups, "1Z5R89390357567127"),
        ]
        for (input, carrier, key) in cases {
            let code = PackageCodes.typed(input)
            #expect(code?.key == key, "\(input)")
            #expect(code?.carrier == carrier, "\(input)")
        }
    }

    @Test func typedWeakCodesNeedNoAppleWhenTheyAreAllThatWasEntered() {
        #expect(PackageCodes.typed("986578788855")?.carrier == .fedex)
        #expect(PackageCodes.typed("9865 7878 8855")?.carrier == .fedex, "typed in groups")
        #expect(PackageCodes.typed("9865 7878 8855")?.key == "986578788855")
        #expect(PackageCodes.typed("3318810025")?.carrier == .dhl)
        #expect(PackageCodes.typed("Tracking: 986578788855")?.carrier == .fedex, "a cue word beside it")
    }

    @Test func typedUnknownCodesAreSavedWithNoCarrier() {
        for input in ["C11031500001879", "LP00123456789012", "1LS7 2345 6789 0123", "986578788856"] {
            let code = PackageCodes.typed(input)
            #expect(code?.carrier == .other, "\(input)")
            #expect(code?.key == PackageCodes.key(input.trimmingCharacters(in: .whitespaces)), "\(input)")
        }
        #expect(PackageCarrier.other.trackingURL(for: "C11031500001879") == nil)
        #expect(PackageCarrier.other.trackingPage == nil)
        #expect(!PackageCarrier.other.isKnown)
    }

    @Test func typedWordsAreNoCode() {
        for input in ["", "   ", "hello", "Call me 986578788855", "ABCDEFGHIJK", "12345", "1Z99", "see https://example.com/123456789",
                      "Pedido: 4024 0071 9896 4 llega mañana", "Please call 123456789012", "Please call 9865 7878 8855",
                      String(repeating: "1", count: 41)] {
            #expect(PackageCodes.typed(input) == nil, "\(input)")
        }
    }
}
