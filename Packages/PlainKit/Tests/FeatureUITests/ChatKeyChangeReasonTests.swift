#if canImport(UIKit)
import BrowserCore
import Foundation
import Testing
import UIKit
@testable import FeatureUI

/// Plain Team not trusted: the app's quiet changed-key notice with its own existing line, and no
/// Check Code (no code settles a key the app does not ship).
@MainActor
struct ChatKeyChangeReasonTests {
    @Test func aReasonReplacesTheUsualLineAndTakesCheckCodeAway() {
        let team = ChatPerson(id: UUID(), name: "Plain Team", handle: "plain.team")
        var notice = ChatMessage(id: UUID(), kind: .keyChange, sender: team, isOwn: false, text: "", date: Date())
        notice.keyChange = ChatKeyChange(isPending: false, isQuiet: true, reason: HelpLine.cantReach.fallback)
        let layout = ChatKeyChangeLayout(message: notice, width: 390, isFirst: true, fonts: ChatFonts(category: .large))
        #expect(layout.quietText == "Plain Team's key changed.")
        #expect(layout.quietReasonText == HelpLine.cantReach.fallback)
        #expect(layout.quietCheck == nil)
        var friend = notice
        friend.keyChange = ChatKeyChange(isPending: false, isQuiet: true)
        #expect(ChatKeyChangeLayout(message: friend, width: 390, isFirst: true, fonts: ChatFonts(category: .large)).quietCheck != nil, "a friend's keeps Check Code")
    }
}
#endif
