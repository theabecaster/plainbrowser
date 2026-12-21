import BrowserCore
import Foundation
import Testing

/// A carrier's tracking page with the code in its address (packages-from-page): every shape per
/// carrier, Plain's own templates read back, and the pages that are not one (home pages, the
/// tracking page with no code, other pages of the site, lookalike hosts, values that are no code).
@Suite struct PackagePagesTests {
    private func found(_ address: String) -> PackageCode? {
        PackagePages.code(in: URL(string: address))
    }

    @Test func eachCarriersTrackingPage() {
        let cases: [(String, String, PackageCarrier)] = [
            ("https://www.ups.com/track?tracknum=1Z999AA10123456784", "1Z999AA10123456784", .ups),
            ("https://www.ups.com/track?loc=en_US&tracknum=1Z5R89390357567127&requester=ST/trackdetails", "1Z5R89390357567127", .ups),
            ("https://www.ups.com/WebTracking/track?track=yes&trackNums=1Z999AA10123456784", "1Z999AA10123456784", .ups),
            ("https://wwwapps.ups.com/WebTracking/processInputRequest?InquiryNumber1=1Z999AA10123456784", "1Z999AA10123456784", .ups),
            ("https://tools.usps.com/go/TrackConfirmAction?tLabels=9400111201080805483016", "9400111201080805483016", .usps),
            ("https://tools.usps.com/go/TrackConfirmAction.action?tLabels=9205590164917312751089", "9205590164917312751089", .usps),
            ("https://tools.usps.com/go/TrackConfirmAction?tLabels=9400111201080805483016%2C9205590164917312751089", "9400111201080805483016", .usps),
            ("https://www.fedex.com/fedextrack/?trknbr=449044304137821", "449044304137821", .fedex),
            ("https://www.fedex.com/wtrk/track/?trknbr=449044304137821", "449044304137821", .fedex),
            ("https://www.fedex.com/apps/fedextrack/?tracknumbers=449044304137821", "449044304137821", .fedex),
            ("https://www.dhl.com/global-en/home/tracking/tracking-express.html?submit=1&tracking-id=1234567891", "1234567891", .dhl),
            ("https://www.dhl.com/us-en/home/tracking/tracking-parcel.html?submit=1&tracking-id=JJD0099999999", "JJD0099999999", .dhl),
            ("https://track.amazon.com/tracking/TBA123456789012", "TBA123456789012", .amazon),
            (
                "https://www.correos.es/es/es/herramientas/localizador/envios/detalle?tracking-number=PQ4F6P0703673180128001A",
                "PQ4F6P0703673180128001A", .correos
            ),
            ("https://www.canadapost-postescanada.ca/track-reperage/en#/search?searchFor=7023210039414604", "7023210039414604", .canadaPost),
            ("https://www.royalmail.com/track-your-item#/tracking-results/RR123456785GB", "RR123456785GB", .post("GB")),
            (
                "https://www.dhl.de/de/privatkunden/pakete-empfangen/verfolgen.html?piececode=00340434161094042557",
                "00340434161094042557", .post("DE")
            ),
            ("https://www.laposte.fr/outils/suivre-vos-envois?code=6A12345678901", "6A12345678901", .post("FR")),
            ("https://www.laposte.fr/outils/track-a-parcel?code=6A12345678901", "6A12345678901", .post("FR")),
        ]
        for (address, key, carrier) in cases {
            let code = found(address)
            #expect(code?.key == key, "\(address)")
            #expect(code?.carrier == carrier, "\(address)")
        }
    }

    /// Plain's own template for every carrier that has one reads back to the same code: a page a
    /// saved package's Track opened shows its glyph filled.
    @Test func plainsOwnTemplatesReadBack() {
        let codes: [(PackageCarrier, String)] = [
            (.ups, "1Z999AA10123456784"), (.usps, "9400111201080805483016"), (.fedex, "449044304137821"), (.dhl, "1234567891"),
            (.amazon, "TBA123456789012"), (.correos, "PQ4F6P0703673180128001A"), (.canadaPost, "7023210039414604"),
            (.post("GB"), "RR123456785GB"), (.post("DE"), "00340434161094042557"), (.post("FR"), "6A12345678901"),
        ]
        for (carrier, key) in codes {
            let url = carrier.trackingURL(for: key)
            #expect(url != nil, "\(carrier.rawValue)")
            let code = PackagePages.code(in: url)
            #expect(code?.key == key, "\(carrier.rawValue)")
            #expect(code?.carrier == carrier, "\(carrier.rawValue)")
        }
    }

    /// The page is the carrier's, so the carrier is the page's: a USPS page tracking another
    /// post's code saves it as USPS's, whose page tracks it.
    @Test func theCarrierIsThePages() {
        #expect(found("https://tools.usps.com/go/TrackConfirmAction?tLabels=LX123456785CN")?.carrier == .usps)
        #expect(found("https://www.fedex.com/fedextrack/?trknbr=123456789012")?.carrier == .fedex)
    }

    @Test func spacesAndCaseInTheValueKeepOneKey() {
        #expect(found("https://www.ups.com/track?tracknum=1z%20999%20aa1%2001%202345%206784")?.key == "1Z999AA10123456784")
        #expect(found("https://www.ups.com/track?TRACKNUM=1Z999AA10123456784")?.key == "1Z999AA10123456784")
    }

    @Test func homeAndOtherPagesHaveNone() {
        for address in [
            "https://www.ups.com/",
            "https://www.ups.com/us/en/Home.page",
            "https://www.ups.com/track",
            "https://www.ups.com/track?loc=en_US",
            "https://www.ups.com/ship?tracknum=1Z999AA10123456784",
            "https://tools.usps.com/go/TrackConfirmAction",
            "https://www.usps.com/",
            "https://www.fedex.com/en-us/home.html",
            "https://www.fedex.com/fedextrack/",
            "https://www.dhl.com/global-en/home.html",
            "https://www.dhl.com/global-en/home/tracking.html",
            "https://track.amazon.com/",
            "https://track.amazon.com/tracking/",
            "https://www.amazon.com/gp/your-account/order-history",
            "https://www.correos.es/es/es/herramientas/localizador/envios",
            "https://www.canadapost-postescanada.ca/track-reperage/en",
            "https://www.canadapost-postescanada.ca/track-reperage/en#/search",
            "https://www.royalmail.com/track-your-item",
            "https://www.laposte.fr/outils/suivre-vos-envois",
            "https://www.estafeta.com/rastrear-envio",
        ] {
            #expect(found(address) == nil, "\(address)")
        }
    }

    /// Whole segments only, and an encoded "/", "&" or "#" inside a value stays inside it.
    @Test func routesAndValuesKeepTheirShape() {
        for address in [
            "https://www.ups.com/trackanything?tracknum=1Z999AA10123456784",
            "https://www.ups.com/us/en/track?tracknum=1Z999AA10123456784",
            "https://www.dhl.com/global-en/home/careers.html?tracking-id=1234567891",
            "https://www.correos.es/es/es/empresas?tracking-number=PQ4F6P0703673180128001A",
            "https://www.dhl.de/de/privatkunden.html?piececode=00340434161094042557",
            "https://www.fedex.com/en-us/shipping.html?trknbr=449044304137821",
            "https://track.amazon.com/tracking/TBA123456789012%2Fjunk",
            "https://track.amazon.com/tracking/TBA123456789012/more",
            "https://www.canadapost-postescanada.ca/track-reperage/en#/search?other=x%26searchFor=7023210039414604",
            "https://www.ups.com/track?other=x%26tracknum=1Z999AA10123456784",
        ] {
            #expect(found(address) == nil, "\(address)")
        }
    }

    @Test func otherSitesAndLookalikesHaveNone() {
        for address in [
            "https://example.com/track?tracknum=1Z999AA10123456784",
            "https://notups.com/track?tracknum=1Z999AA10123456784",
            "https://ups.com.example.net/track?tracknum=1Z999AA10123456784",
            "https://www.google.com/search?q=1Z999AA10123456784",
            "https://parcelsapp.com/en/tracking/1Z999AA10123456784",
            "https://amazon.com/tracking/TBA123456789012",
            // Not https: a page that could be anyone's on the way.
            "http://www.ups.com/track?tracknum=1Z999AA10123456784",
            "file:///track?tracknum=1Z999AA10123456784",
        ] {
            #expect(found(address) == nil, "\(address)")
        }
        #expect(PackagePages.code(in: nil) == nil)
    }

    @Test func valuesThatAreNoCodeHaveNone() {
        for value in ["hello", "12345", "Your%20package%201Z999AA10123456784", "1Z999AA10123456784%3Cscript%3E", "%20"] {
            #expect(found("https://www.ups.com/track?tracknum=\(value)") == nil, "\(value)")
        }
        #expect(found("https://www.ups.com/track?tracknum=" + String(repeating: "1", count: 80)) == nil)
    }
}

/// The glyph's predicate (docs/state-rules.md §3, "Package glyph in the pill").
@Suite struct PillPackageRuleTests {
    private func rules(_ change: (inout ChromeState) -> Void) -> ControlRules {
        var state = ChromeState()
        state.hasTab = true
        state.hasPage = true
        state.condition = .loaded
        change(&state)
        return ControlRules(state)
    }

    @Test func showsOnALoadedOrLoadingPage() {
        #expect(rules { _ in }.pillPackage(.unsaved) == .unsaved)
        #expect(rules { _ in }.pillPackage(.saved) == .saved)
        #expect(rules { $0.condition = .loading }.pillPackage(.unsaved) == .unsaved)
        #expect(rules { _ in }.pillPackage(.hidden) == .hidden)
    }

    @Test func hiddenWhereItCannotHelp() {
        #expect(rules { $0.isPrivate = true }.pillPackage(.unsaved) == .hidden)
        #expect(rules { $0.hasPage = false }.pillPackage(.unsaved) == .hidden)
        #expect(rules { $0.isEditing = true }.pillPackage(.saved) == .hidden)
        #expect(rules { $0.isHidingItems = true }.pillPackage(.unsaved) == .hidden)
        #expect(rules { $0.condition = .failed }.pillPackage(.unsaved) == .hidden)
        #expect(rules { $0.condition = .crashed }.pillPackage(.unsaved) == .hidden)
        #expect(rules {
            $0.condition = .failed
            $0.isReaderOpen = true
        }.pillPackage(.unsaved) == .unsaved)
    }
}
