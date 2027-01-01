import BrowserCore
import DesignSystem
import Foundation
import Testing
@testable import FeatureUI
#if os(iOS)
import UIKit
#endif

/// In a short window the header is one row as tall as what it holds; its picture and the tiles
/// start at the cards' edge.
@MainActor @Suite(.serialized) struct ChatInfoLayoutTests: ChatGalleryTestSupport {
    #if os(iOS)
    /// The Duo's outer screen (under `messagesInfoCompactHeaderBelowHeight`) and the iPhone 17 (the
    /// centred header).
    @Test(arguments: [CGSize(width: 466, height: 678), CGSize(width: 402, height: 874)])
    func theHeaderIsAsTallAsItsContentAndEdgesLineUp(_ size: CGSize) async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        await model.picturesWritten()
        let container = UIViewController()
        let state = ChatInfoState(model: model, conversation: chat)
        let controller = ChatInfoViewController(state: state, host: StubHost(), onFold: nil)
        try await withWindow(frame: CGRect(origin: .zero, size: size), root: container) { _ in
            embedChild(controller, in: container)
            defer { removeChild(controller) }
            try await until(controller, "the first page is listed", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.listedForTest.isEmpty && !controller.readingForTest
            }
            controller.view.layoutIfNeeded()
            controller.collectionView.layoutIfNeeded()
            let compact = size.height < FixedChoices.messagesInfoCompactHeaderBelowHeight
            #expect(state.compactHeader == compact)

            let header = try #require(controller.collectionView.layoutAttributesForItem(at: IndexPath(item: 0, section: 0)))
            let cell = try #require(controller.collectionView.cellForItem(at: IndexPath(item: 0, section: 0)))
            cell.layoutIfNeeded()
            // Its content's own height, and a little air.
            let content = cell.contentView.systemLayoutSizeFitting(
                CGSize(width: header.frame.width, height: UIView.layoutFittingCompressedSize.height),
                withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel
            ).height
            #expect(header.frame.height <= content + 1, "header \(header.frame.height) against its content \(content)")
            if compact {
                // One row: the picture (52) and two lines beside it, not the tall header's room.
                #expect(header.frame.height < 100, "compact header \(header.frame.height)")
            }

            let group = try #require(controller.collectionView.layoutAttributesForItem(at: IndexPath(item: 0, section: 1)))
            let tiles = try #require(controller.collectionView.layoutAttributesForItem(at: IndexPath(item: 0, section: 2)))
            #expect(abs(group.frame.minX - tiles.frame.minX) < 0.5, "card \(group.frame) tiles \(tiles.frame)")
            #expect(abs(group.frame.maxX - tiles.frame.maxX) < 0.5, "card \(group.frame) tiles \(tiles.frame)")
        }
    }
    #endif
}
