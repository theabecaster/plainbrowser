#if canImport(UIKit)
import FeatureUI
import Foundation

// TEMPORARY (media-ui lane): the media calls of `MessagesUIModel` until the engine lane's adapter
// implements them in MessagesService+UI.swift. Delete this file when that lands.
extension MessagesServiceModel {
    @discardableResult
    func send(text: String, attachments: [ChatAttachmentDraft], replyingTo: UUID?, in conversation: UUID) -> [UUID] {
        guard !text.isEmpty else { return [] }
        return [send(text: text, card: nil, replyingTo: replyingTo, in: conversation)]
    }

    func transfer(of message: UUID) -> Double? { nil }

    func load(_ message: UUID, item index: Int, in conversation: UUID) {}
}
#endif
