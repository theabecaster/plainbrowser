#if DEBUG
import PlainShared
import SwiftUI
import XCTest

/// Design proof for the countdown card in each app icon's colors (countdown-card-colors): the
/// Lock Screen card's own view, drawn in the host app at the card's size, in the states a
/// simulator's Lock Screen never shows: the day (paper) ground, always-on dim, and stale. The
/// system's card shape is stood in for by a 24 pt rounded rectangle (`containerShape`) and its
/// background by the card's own paper or night: the system draws both on a phone. Pictures only,
/// on request (`PLAIN_CAPTURE=1`); the lead reads them.
@MainActor
final class CountdownCardRenderTests: XCTestCase {
    func testEveryIconOnEveryGround() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let now = Date()
        let face = CountdownCardFace(photo: nil, initial: "A", wash: 2, group: nil, sensitive: false)
        func record(answer: String?, words: Bool = true, label: String = "Rocket League at 9") -> CountdownActivityRecord {
            CountdownActivityRecord(
                key: "render", conversationID: "c", messageID: "m", label: words ? label : nil, sender: words ? "Ana" : nil,
                start: now.timeIntervalSince1970 - 120, canAnswer: true, answer: answer, rev: 1, accountTag: "render",
                face: words ? face : nil
            )
        }
        let running = CountdownActivityAttributes.ContentState(e: now.timeIntervalSince1970 + 18 * 60 + 42, z: 0)
        let zero = CountdownActivityAttributes.ContentState(e: now.timeIntervalSince1970 - 1, z: 1)
        struct Look { var name: String; var record: CountdownActivityRecord; var state: CountdownActivityAttributes.ContentState; var stale = false; var dimmed = false }
        let looks = [
            Look(name: "answer", record: record(answer: "in"), state: running),
            Look(name: "open", record: record(answer: nil), state: running),
            Look(name: "now", record: record(answer: "late", label: "I'm on"), state: zero),
            Look(name: "stale", record: record(answer: "in"), state: running, stale: true),
            // Stale at zero with no word yet: "Now" from the wall clock, its ring muted, its word not.
            Look(name: "stale-zero", record: record(answer: "in"), state: CountdownActivityAttributes.ContentState(e: now.timeIntervalSince1970 - 5, z: 0), stale: true),
            Look(name: "dimmed", record: record(answer: "in"), state: running, dimmed: true),
            Look(name: "dimmed-zero", record: record(answer: "late", label: "I'm on"), state: zero, dimmed: true),
            Look(name: "hidden", record: record(answer: nil, words: false), state: running),
            // An answer being taken (countdown-answer-pending): Late waits over In, its bar 2 s in;
            // then refused: the failed mark on Late, In as it was.
            Look(name: "waiting", record: record(answer: "in"), state: CountdownCardPending.pending(running, answer: "late", since: now.timeIntervalSince1970 - 2)),
            Look(name: "refused", record: record(answer: "in"), state: CountdownCardPending.failed(running, answer: "late")),
        ]
        for icon in CountdownCardIcon.allCases {
            for dark in [false, true] {
                for look in looks {
                    let ground = CountdownColors.paper(dark: dark)
                    let view = CountdownLockView(record: look.record, accountTag: "render", state: look.state)
                        .environment(\.countdownLook, CountdownLook(icon: icon, stale: look.stale))
                        .environment(\.colorScheme, dark ? .dark : .light)
                        .environment(\.isLuminanceReduced, look.dimmed)
                        .background(ground.opacity(look.dimmed ? 0.7 : 1))
                        .containerShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                        .frame(width: 370)
                        .padding(12)
                        .background(Color(white: dark ? 0.12 : 0.55))
                    let renderer = ImageRenderer(content: view)
                    renderer.scale = 3
                    let image = try XCTUnwrap(renderer.uiImage, "\(icon) \(look.name)")
                    let attachment = XCTAttachment(image: image)
                    attachment.name = "render-\(icon.rawValue)-\(dark ? "dark" : "light")-\(look.name)"
                    attachment.lifetime = .keepAlways
                    add(attachment)
                }
            }
        }
    }
}
#endif
