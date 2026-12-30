import BrowserCore
import Foundation
import Testing

/// App Review's install carries a `sandboxReceipt` as TestFlight's does, and must never be sent to
/// TestFlight.
@Suite struct PassportUpdateTests {
    @Test func everyInstallOpensPlainsStorePage() {
        let urls = FixedChoices.passportUpdateURLs
        #expect(urls.first.absoluteString == "itms-apps://apps.apple.com/app/id6839659861")
        #expect(urls.fallback.absoluteString == "https://apps.apple.com/app/id6839659861")
        #expect(urls.first.scheme != "itms-beta" && !urls.fallback.absoluteString.contains("testflight"))
    }
}
