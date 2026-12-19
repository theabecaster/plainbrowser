#if canImport(UIKit)
import BrowserCore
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

/// Saved packages' live status through Messages' session (docs/messages-api.md §16b): the service
/// of the moment, found at each ask (Messages starts after the first frame). No service yet: no
/// answer, asked again on the next open.
nonisolated struct MessagesPackageStatusSource: PackageStatusSource {
    @MainActor static var service: MessagesService? { (MessagesEntry.model as? MessagesServiceModel)?.service }

    func status(_ requests: [PackageStatusRequest]) async throws -> [PackageStatusAnswer] {
        guard let service = await Self.service else { throw PackageStatusSourceError.unavailable }
        do {
            return try await service.packageStatus(requests.map { (code: $0.code, carrier: $0.carrier) })
        } catch let error as MessagesError {
            switch error {
            case .notSignedIn, .noAccount: throw PackageStatusSourceError.signedOut
            case .rateLimited(let retryAfter): throw PackageStatusSourceError.rateLimited(retryAfter: retryAfter)
            default: throw PackageStatusSourceError.unavailable
            }
        }
    }

    func forget(_ keys: [String]) async -> Bool {
        guard let service = await Self.service else { return false }
        return await service.packageForget(keys)
    }
}

extension MessagesEntry {
    /// Where the window's packages ask their live status: the design fixtures' made-up answers
    /// under `-PlainMessagesDesign`, else Messages' session.
    public static var packageStatusSource: any PackageStatusSource {
        #if DEBUG
        if isDesignMode {
            return PackageStatusFakeSource(signedOut: ProcessInfo.processInfo.arguments.contains("-PlainPackagesSignedOut"))
        }
        #endif
        return MessagesPackageStatusSource()
    }
}
#endif
