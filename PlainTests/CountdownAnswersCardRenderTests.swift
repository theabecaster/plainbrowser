#if DEBUG
import PlainShared
import SwiftUI
import UIKit
import XCTest

/// The countdown card's answers (countdown-answers-clear): the paper (day) card, which the
/// simulator's Lock Screen never shows, with "👍 I'm in", "⏳ Late", "👎 Can't", first time and
/// answered, drawn twice five seconds apart; and the expanded island with a long name and two
/// lines of words, whose answers must never be cut.
@MainActor
final class CountdownAnswersCardRenderTests: XCTestCase {
    private func record(tag: String, answer: String?, sender: String = "Ana", label: String = "Rocket League at 9") -> CountdownActivityRecord {
        let now = Date().timeIntervalSince1970
        return CountdownActivityRecord(
            key: "render-\(tag)", conversationID: "c", messageID: "m", label: label, sender: sender, start: now - 120, canAnswer: true,
            answer: answer, rev: 1, accountTag: tag,
            face: CountdownCardFace(photo: nil, initial: String(sender.prefix(1)), wash: 2, group: nil, sensitive: false)
        )
    }

    private var running: CountdownActivityAttributes.ContentState {
        CountdownActivityAttributes.ContentState(e: Date().timeIntervalSince1970 + 18 * 60 + 42, z: 0)
    }

    /// The expanded island's row fits the system's expanded height (160 pt with the camera's
    /// 37 pt band above it), first time, with a long name and two lines of words, at the default
    /// and the largest text the island takes: the answers are always whole.
    func testTheExpandedIslandNeverCutsTheAnswers() throws {
        let long = record(
            tag: "render-long-\(UUID().uuidString)", answer: nil, sender: "Maximiliano Fernández-Okafor",
            label: "Leaving for the airport in twenty, last call for rides and bags"
        )
        for size in [DynamicTypeSize.large, .xxLarge] {
            let view = CountdownExpandedView(record: long, accountTag: long.accountTag, state: running)
                .environment(\.colorScheme, .dark)
                .environment(\.dynamicTypeSize, size)
            let host = UIHostingController(rootView: view)
            let fit = host.sizeThatFits(in: CGSize(width: 359, height: CGFloat.greatestFiniteMagnitude))
            XCTAssertLessThanOrEqual(fit.height, 160 - 37, "\(size): the row and its answers fit the expanded island")
        }
    }

    /// The day card and the island, first time and answered, each drawn twice 5 s apart, as
    /// pictures for the lead (`PLAIN_CAPTURE=1`).
    func testCaptureDayCardAndIsland() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let first = record(tag: "render-first-\(UUID().uuidString)", answer: nil)
        let answered = record(tag: "render-answered-\(UUID().uuidString)", answer: "in")
        let long = record(
            tag: "render-long-\(UUID().uuidString)", answer: nil, sender: "Maximiliano Fernández-Okafor",
            label: "Leaving for the airport in twenty, last call for rides and bags"
        )
        let state = running
        for moment in ["0s", "5s"] {
            for (name, r) in [("first", first), ("answer", answered)] {
                for dark in [false, true] {
                    let card = CountdownLockView(record: r, accountTag: r.accountTag, state: state)
                        .environment(\.countdownLook, CountdownLook(icon: .dawn, stale: false))
                        .environment(\.colorScheme, dark ? .dark : .light)
                        .background(CountdownColors.paper(dark: dark))
                        .containerShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                        .frame(width: 370)
                        .padding(12)
                        .background(Color(white: dark ? 0.12 : 0.55))
                    try attach(card, "day-card-\(name)-\(dark ? "dark" : "light")-\(moment)")
                }
            }
            for (name, r) in [("first-long", long), ("answer", answered)] {
                let island = CountdownExpandedView(record: r, accountTag: r.accountTag, state: state)
                    .environment(\.countdownLook, CountdownLook(icon: .dawn, stale: false))
                    .environment(\.colorScheme, .dark)
                    .frame(width: 359)
                    .padding(.horizontal, 6).padding(.top, 37).padding(.bottom, 14)
                    .background(RoundedRectangle(cornerRadius: 44, style: .continuous).fill(.black))
                    .padding(12)
                    .background(Color(white: 0.3))
                try attach(island, "island-expanded-\(name)-\(moment)")
            }
            if moment == "0s" {
                // The second picture five seconds later: the moment itself is the event.
                let later = expectation(description: "five seconds on")
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { later.fulfill() }
                wait(for: [later], timeout: 10)
            }
        }
    }

    private func attach(_ view: some View, _ name: String) throws {
        let renderer = ImageRenderer(content: view)
        renderer.scale = 3
        let image = try XCTUnwrap(renderer.uiImage, name)
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
#endif
