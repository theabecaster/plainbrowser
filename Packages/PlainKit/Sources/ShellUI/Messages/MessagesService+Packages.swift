#if canImport(UIKit)
import FeatureUI
import Foundation
import Messages

// Where a saved package was mentioned (docs/research/tracking-codes.md §8.2), as the Packages
// detail reads it: the engine's local index, in the interface's types.
extension MessagesServiceModel {
    func packageMentions(key: String) async -> [PackageMentionItem] {
        await service.packageMentions(key: key).compactMap { found in
            guard let chat = UUID(uuidString: found.conversationID), let message = UUID(uuidString: found.messageID) else { return nil }
            return PackageMentionItem(conversationID: chat, messageID: message, sentAt: found.sentAt, isOwn: found.isOwn, senderName: found.senderName)
        }
    }
}
#endif
