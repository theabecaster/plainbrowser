import Testing
@testable import BrowserCore

@Suite struct FramelessPaperTests {
    @Test func onlyWhereNothingElseGoesOn() {
        let quiet = FramelessPaperMoment()
        #expect(quiet.isQuiet)
        var far = quiet
        far.isNear = false
        #expect(!far.isQuiet)
        for busy in [\FramelessPaperMoment.isLaunching, \.waitsForPage, \.isMoving, \.isTyping, \.isShortOfMemory] {
            var moment = quiet
            moment[keyPath: busy] = true
            #expect(!moment.isQuiet, "\(busy)")
        }
    }
}
