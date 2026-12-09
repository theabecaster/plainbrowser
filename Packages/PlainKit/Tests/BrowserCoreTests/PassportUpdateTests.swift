import BrowserCore
import Foundation
import Testing

/// Update Plain leads where the install gets its updates (store-1-0): an App Store install must
/// never be sent to TestFlight.
@Suite struct PassportUpdateTests {
    @Test func appStoreInstallOpensPlainsStorePage() {
        let urls = FixedChoices.passportUpdateURLs(testFlight: false)
        #expect(urls.first.absoluteString == "itms-apps://apps.apple.com/app/id6839659861")
        #expect(urls.fallback.absoluteString == "https://apps.apple.com/app/id6839659861")
        #expect(!urls.first.absoluteString.contains("beta") && !urls.fallback.absoluteString.contains("testflight"))
    }

    @Test func testFlightInstallOpensTestFlight() {
        let urls = FixedChoices.passportUpdateURLs(testFlight: true)
        #expect(urls.first.scheme == "itms-beta")
        #expect(urls.fallback.absoluteString == "https://apps.apple.com/app/testflight/id899247664")
    }
}
