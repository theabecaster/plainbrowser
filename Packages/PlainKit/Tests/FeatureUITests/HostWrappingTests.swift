import Testing
@testable import FeatureUI

/// The Privacy Report's host names wrap anywhere and never gain a hyphen (`HostWrapping`).
@Suite struct HostWrappingTests {
    @Test func everyCharacterIsABreakAndNothingIsAdded() {
        let host = "www.googletagmanager.com"
        let shown = HostWrapping.breakable(host)
        #expect(shown.replacingOccurrences(of: "\u{200B}", with: "") == host, "the same host, nothing added")
        #expect(shown.split(separator: "\u{200B}").allSatisfy { $0.count == 1 }, "a break between every two characters")
        #expect(!shown.contains("-") && !shown.contains("\u{00AD}"), "no hyphen, no soft hyphen")
        #expect(HostWrapping.breakable("") == "")
    }
}
