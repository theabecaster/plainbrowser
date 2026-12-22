import BrowserCore
import Foundation

// Where a package was mentioned, in the made-up data: its messages read as they are.
extension MessagesFixtureModel {
    public func packageMentions(key: String) async -> [PackageMentionItem] {
        history.flatMap { conversation, messages in
            messages.compactMap { message -> PackageMentionItem? in
                guard !message.isHidden, PackageCodes.indexable(message.text).contains(where: { $0.key == key }) else { return nil }
                return PackageMentionItem(
                    conversationID: conversation, messageID: message.id, sentAt: message.date, isOwn: message.isOwn, senderName: message.sender.name
                )
            }
        }
        .sorted { $0.sentAt > $1.sentAt }
    }
}
