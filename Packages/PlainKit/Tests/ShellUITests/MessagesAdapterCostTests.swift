#if canImport(UIKit)
import FeatureUI
import Foundation
import Messages
@testable import ShellUI
import Testing

/// What the adapter's conversion costs on the main thread as a conversation's window grows
/// (chat-send-scroll lane): `messages(in:)` turns every loaded item into a bubble's message each
/// time the screen asks. At 60, 600 and 3,000 items, the median of five in milliseconds, printed as
/// `COST` lines. Debug builds: the numbers compare runs.
@MainActor
struct MessagesAdapterCostTests {
    /// The tray's picture stands in for the bubble's under the id the engine gives the item.
    @Test func aSentPicturesIDIsTheOneTheScreenLooksUp() throws {
        let id = UUID()
        let me = MessageItem.Sender(accountID: "a0000000-0000-0000-0000-000000000002", handle: "abe", name: "Abe", isMe: true)
        func item(_ states: [MessageAttachment.State]) -> MessageItem { MessageItem(
            id: MessagesServiceModel.string(id), conversationID: "c0000000-0000-0000-0000-000000000001", sender: me, sentAt: Date(),
            content: .media(states.enumerated().map { MessageAttachment(index: $0, kind: .photo, state: $1, mimeType: "image/jpeg") }, text: nil), reactions: [], delivery: .sending
        ) }
        let message = try #require(MessagesServiceModel.message(item([.ready, .uploading])))
        #expect(message.media.map(\.id) == (0..<2).map { ChatMedia.id(of: id, index: $0) })
        // Its bar stands near the end only once every item is up.
        #expect(!message.itemsAreUp)
        #expect(MessagesServiceModel.message(item([.ready, .ready]))?.itemsAreUp == true)
    }

    @Test func convertingTheWindow() {
        let ana = MessageItem.Sender(accountID: "a0000000-0000-0000-0000-000000000001", handle: "ana", name: "Ana", isMe: false)
        let me = MessageItem.Sender(accountID: "a0000000-0000-0000-0000-000000000002", handle: "abe", name: "Abe", isMe: true)
        let lines = ["On my way", "Did anyone check the weather for Sunday?", "Yes", "That makes sense. I think the second loop is better."]
        for count in [60, 600, 3000] {
            let items = (0..<count).map { index in
                MessageItem(
                    id: UUID().uuidString, conversationID: "c0000000-0000-0000-0000-000000000001", sender: index % 3 == 0 ? me : ana,
                    sentAt: Date(timeIntervalSince1970: 1_765_000_000 + Double(index) * 60), content: .text(lines[index % lines.count]),
                    reactions: index % 5 == 2 ? [.init(emoji: "👍", count: 1, includesMe: false, senders: [ana.accountID])] : [],
                    delivery: index % 3 == 0 ? .read : nil
                )
            }
            var times: [Double] = []
            for _ in 0..<5 {
                let start = ContinuousClock.now
                let messages = items.compactMap(MessagesServiceModel.message)
                let elapsed = ContinuousClock.now - start
                times.append(Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15)
                #expect(messages.count == count)
            }
            print("COST adapter.convert n=\(count) ms=\(String(format: "%.2f", times.sorted()[2]))")
            // A message comes in: the window slid by one. Only the new item is converted; the rest
            // are matched by place with the last window's.
            let last = (items, items.map(MessagesServiceModel.message))
            let newcomer = MessageItem(
                id: UUID().uuidString, conversationID: "c0000000-0000-0000-0000-000000000001", sender: ana,
                sentAt: Date(timeIntervalSince1970: 1_765_000_000 + Double(count) * 60), content: .text("Coffee after?"), reactions: [], delivery: nil
            )
            let slid = Array(items.dropFirst()) + [newcomer]
            var slides: [Double] = []
            for _ in 0..<5 {
                let start = ContinuousClock.now
                let each = MessagesServiceModel.convert(slid, reusing: last)
                let elapsed = ContinuousClock.now - start
                slides.append(Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15)
                #expect(each.count == count && each.last??.id.uuidString == newcomer.id)
            }
            print("COST adapter.slide n=\(count) ms=\(String(format: "%.2f", slides.sorted()[2]))")
            // The newest join or leave line, even far up, comes with the read's conversion (off the
            // main actor), so `members(of:)` never walks the window for it on each message
            // (Codex review on d01f5bc30).
            var withJoin = items
            withJoin[5] = MessageItem(
                id: "join", conversationID: "c0000000-0000-0000-0000-000000000001", sender: ana,
                sentAt: withJoin[5].sentAt, content: .notice(.added([ana])), reactions: [], delivery: nil
            )
            let made = MessagesServiceModel.derive(withJoin, last: nil) as? MessagesServiceModel.Converted
            #expect(made?.memberChange == "join", "the join line was not found with the conversion")
        }
    }
}
#endif
