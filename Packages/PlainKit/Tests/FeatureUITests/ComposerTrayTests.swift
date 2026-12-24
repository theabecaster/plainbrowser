#if os(iOS)
import BrowserCore
import DesignSystem
@testable import FeatureUI
import Foundation
import Testing
import UIKit

/// What is picked and not sent yet (owner, 2026-12-23: "a way to view the videos once I've picked
/// them and haven't sent yet"): its tile, and the viewer it opens in.
@MainActor
@Suite(.serialized) struct ComposerTrayTests: ChatGalleryTestSupport {
    private let conversation = MessagesFixtureModel.id(0x102)

    private func draft(_ kind: ChatAttachmentDraft.Kind, _ file: URL = URL(filePath: "/nowhere/item/film.mp4"), aspect: Double? = 0.5625, isReading: Bool = false) -> ChatAttachmentDraft {
        ChatAttachmentDraft(
            kind: kind, file: file, name: file.lastPathComponent, aspect: aspect, durationSeconds: kind == .video ? 22 : nil, isReading: isReading
        )
    }

    /// The chat on a phone, `height` of it left over the keyboard.
    private func chat(height: CGFloat = 844) async throws -> (ConversationViewController, UIWindow) {
        let model = MessagesFixtureModel(.standard, sendDelay: .seconds(600))
        let controller = ConversationViewController(conversation: conversation, model: model, host: TrayHost())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: height))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        return (controller, window)
    }

    private func all(_ view: UIView, _ identifier: String) -> [UIView] {
        (view.accessibilityIdentifier == identifier ? [view] : []) + view.subviews.flatMap { all($0, identifier) }
    }

    // MARK: The tile

    @Test func aTileHasItsPicturesShape() {
        #expect(ComposerTraySize.width(aspect: 0.5625, height: 112) == 84)
        #expect(ComposerTraySize.width(aspect: 1, height: 112) == 112)
        #expect(ComposerTraySize.width(aspect: 16.0 / 9, height: 112) == 150)
        #expect(ComposerTraySize.width(aspect: nil, height: 112) == 84, "still read: as narrow as it can be")
        #expect(ComposerTraySize.width(aspect: 0, height: 72) == 76)
        #expect(ComposerTraySize.width(aspect: 9, height: 72) == 112)
    }

    /// The owner's phone, closed and upright with the keyboard up, has the full tile (316 pt of
    /// room, measured); only a phone on its side has the smallest.
    @Test func theTileFollowsTheRoom() {
        func height(_ room: CGFloat) -> CGFloat { ComposerTraySize.height(room: room, line: 20.3) }
        #expect(height(426) == 112 && height(316) == 112)
        #expect(height(240) == 93)
        #expect(height(150) == 72 && height(0) == 72)
        #expect(ComposerTraySize.height(room: 316, line: 47.7) == 101, "larger text needs more of it for the chat")
    }

    /// Lines added to the draft take room from the chat, never from the tile.
    @Test func aLongerDraftLeavesTheTileAlone() async throws {
        let (controller, window) = try await chat(height: 360)
        defer { window.isHidden = true }
        let item = draft(.video)
        controller.composer.addAttachments([item])
        controller.view.layoutIfNeeded()
        let before = try #require(controller.composer.trayTile(of: item.id)).bounds.size
        #expect(before.height < 112)
        controller.composer.text = "one\ntwo\nthree"
        controller.view.layoutIfNeeded()
        #expect(controller.composer.trayTile(of: item.id)?.bounds.size == before)
    }

    /// The × keeps its 44 pt, some of it past the corner, and never takes a tap on the play sign's
    /// middle, on any tile.
    @Test func theCrossStaysOffTheMiddle() async throws {
        for height in [844, 350, 280] as [CGFloat] {
            for aspect in [0.3, 0.5625, 1, 1.78, 4] {
                let (controller, window) = try await chat(height: height)
                defer { window.isHidden = true }
                let composer = controller.composer, item = draft(.video, aspect: aspect)
                composer.addAttachments([item])
                controller.view.layoutIfNeeded()
                controller.view.layoutIfNeeded()
                let tile = try #require(composer.trayTile(of: item.id)), cross = try #require(all(composer, "chat.composer.tray.remove").first)
                #expect(height == 844 ? tile.bounds.height == 112 : height == 280 ? tile.bounds.height == 72 : (73..<112).contains(tile.bounds.height), "\(height), \(aspect): \(tile.bounds)")
                #expect(cross.bounds.size == CGSize(width: 44, height: 44))
                let frame = composer.convert(cross.bounds, from: cross), middle = composer.convert(CGPoint(x: tile.bounds.midX, y: tile.bounds.midY), from: tile)
                #expect(!frame.contains(middle), "\(height), \(aspect): \(frame), \(middle)")
                #expect(composer.hitTest(middle, with: nil) === tile)
                // Just past the tile's corner it is still the ×.
                let corner = composer.convert(CGPoint(x: tile.bounds.maxX + 4, y: tile.bounds.minY + 10), from: tile)
                #expect(composer.hitTest(corner, with: nil) === cross)
            }
        }
    }

    /// Play and × stand on the same dark disc, Play's the larger, whatever the tile's size.
    @Test func playAndTheCrossAreOneFamily() async throws {
        func discs(_ view: UIView) -> [CGFloat] {
            let dark = view.backgroundColor == UIColor.black.withAlphaComponent(FixedChoices.messagesSendingCancelShade)
            return (dark ? [view.bounds.width] : []) + view.subviews.flatMap(discs)
        }
        for height in [844, 280] as [CGFloat] {
            let (controller, window) = try await chat(height: height)
            defer { window.isHidden = true }
            let item = draft(.video)
            controller.composer.addAttachments([item])
            controller.view.layoutIfNeeded()
            controller.view.layoutIfNeeded()
            #expect(discs(try #require(controller.composer.trayTile(of: item.id)?.superview)).sorted() == [24, 34], "\(height)")
        }
    }

    /// Files keep their row; only a tray with a picture is a tall one.
    @Test func aTrayOfFilesStaysLow() async throws {
        let (controller, window) = try await chat()
        defer { window.isHidden = true }
        controller.view.layoutIfNeeded()
        let empty = controller.composer.bounds.height
        controller.composer.addAttachments([draft(.file, aspect: nil)])
        controller.view.layoutIfNeeded()
        let files = controller.composer.bounds.height
        controller.composer.addAttachments([draft(.photo)])
        controller.view.layoutIfNeeded()
        #expect(files > empty && controller.composer.bounds.height > files + 40)
        #expect(all(controller.composer, "chat.composer.tray.open").count == 1, "a file opens nothing")
    }

    @Test func voiceOverHearsWhatItIsAndThatItPlays() async throws {
        let (controller, window) = try await chat()
        defer { window.isHidden = true }
        let video = draft(.video), photo = draft(.photo), reading = draft(.video, aspect: nil, isReading: true)
        controller.composer.addAttachments([video, photo, reading])
        let first = try #require(controller.composer.trayTile(of: video.id)), second = try #require(controller.composer.trayTile(of: photo.id))
        #expect(first.accessibilityLabel == MessagesWording.playVideo && first.accessibilityValue == "0:22" && first.accessibilityTraits.contains(.button))
        #expect(second.accessibilityLabel == MessagesWording.photo && second.accessibilityValue == nil)
        #expect(controller.composer.trayTile(of: reading.id)?.isAccessibilityElement == false)
        #expect(all(controller.composer, "chat.composer.tray.remove").count == 3)
    }

    /// An item that was read takes its picture's shape in the place it had.
    @Test func aReadItemGrowsIntoItsShape() async throws {
        let (controller, window) = try await chat()
        defer { window.isHidden = true }
        var item = draft(.video, aspect: nil, isReading: true)
        controller.composer.addAttachments([item])
        controller.view.layoutIfNeeded()
        #expect(controller.composer.trayTile(of: item.id)?.bounds.width == 84)
        item.isReading = false
        item.aspect = 16.0 / 9
        controller.composer.fillAttachment(item, picture: nil)
        controller.view.layoutIfNeeded()
        #expect(controller.composer.trayTile(of: item.id)?.bounds.width == 150)
    }

    // MARK: The viewer

    private func until(_ what: String, _ done: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !done(), ContinuousClock.now < deadline { await waitDisplayFrames(1) }
        #expect(done(), "\(what)")
    }

    private func opened(_ controller: ConversationViewController, _ id: UUID) async throws -> MediaViewerController {
        controller.composer.onOpenPicked(id)
        let viewer = try #require(controller.presentedViewController as? MediaViewerController)
        try await until("it opened") { !viewer.isOpeningForTest }
        return viewer
    }

    /// The same viewer, on the picked file itself, with nothing a message has: no title, no Save,
    /// no Share. The words and the tray are as they were after it.
    @Test func aPickedVideoOpensAndPlaysAndLeavesTheDraftAlone() async throws {
        let folder = try ChatVideoTests.Folder()
        let file = try folder.copy(await FixtureMedia.video(), as: "clip.mp4")
        let (controller, window) = try await chat()
        defer { window.isHidden = true }
        let film = draft(.video, file, aspect: 16.0 / 9), photo = draft(.photo, try folder.picture("still.jpg", .jpeg), aspect: 1.5)
        controller.composer.text = "Look"
        controller.composer.addAttachments([film, draft(.file, aspect: nil), photo, draft(.video, aspect: nil, isReading: true)])
        controller.view.layoutIfNeeded()
        let before = controller.composer.attachments
        let viewer = try await opened(controller, film.id)
        #expect(viewer.showsPicked && viewer.messages == [film.id, photo.id], "a file and one still read are not in it")
        #expect(viewer.barForTest == ["viewer.close"])
        let page = try #require(viewer.pagesView.cellForItem(at: IndexPath(item: 0, section: 0)) as? MediaViewerPage)
        try await until("it plays") { page.playback != nil }
        #expect(viewer.file(of: MediaViewerItem(media: ChatMedia(id: "", index: 0, kind: .video, aspect: 1), message: film.id, sender: "", date: Date(), isPicked: true)) == file, "no copy")
        viewer.close()
        try await until("it closed") { controller.presentedViewController == nil }
        #expect(controller.composer.text == "Look" && controller.composer.attachments == before)
        #expect(controller.composer.alpha == 1)
        #expect(controller.composer.trayTile(of: film.id)?.superview?.alpha == 1, "its tile is back")
    }

    /// Close and Send in one breath: the viewer lets go, and the message has the file.
    @Test func sendRightAfterClosingGoes() async throws {
        let folder = try ChatVideoTests.Folder()
        let film = draft(.video, try folder.copy(await FixtureMedia.video(), as: "clip.mp4"), aspect: 16.0 / 9)
        let (controller, window) = try await chat()
        defer { window.isHidden = true }
        controller.composer.addAttachments([film])
        let viewer = try await opened(controller, film.id)
        viewer.close()
        controller.composer.send()
        #expect(controller.composer.attachments.isEmpty)
        try await until("it closed") { controller.presentedViewController == nil }
        #expect(FileManager.default.fileExists(atPath: film.file.path))
    }

    /// A Send that waits for an item still read never goes from under the viewer.
    @Test func openingOneEndsASendThatWaits() async throws {
        let folder = try ChatVideoTests.Folder()
        let photo = draft(.photo, try folder.picture("still.jpg", .jpeg), aspect: 1.5)
        var late = draft(.photo, aspect: nil, isReading: true)
        let (controller, window) = try await chat()
        defer { window.isHidden = true }
        controller.composer.addAttachments([photo, late])
        controller.composer.send()
        let viewer = try await opened(controller, photo.id)
        late.isReading = false
        controller.composer.fillAttachment(late, picture: nil)
        #expect(controller.composer.attachments.count == 2, "still there")
        viewer.closeNow()
    }

    /// One still read, one that is gone, and a second tap open nothing.
    @Test func onlyWhatIsHereOpens() async throws {
        let (controller, window) = try await chat()
        defer { window.isHidden = true }
        let reading = draft(.video, aspect: nil, isReading: true)
        controller.composer.addAttachments([reading])
        controller.composer.onOpenPicked(reading.id)
        controller.composer.onOpenPicked(UUID())
        #expect(controller.presentedViewController == nil)
    }
}

private final class TrayHost: ConversationHost {
    func conversation(_ conversation: ConversationViewController, openPost message: ChatMessage) {}
    func conversation(_ conversation: ConversationViewController, openLink url: URL) {}
    func conversationShowInfo(_ conversation: ConversationViewController) {}
    func conversationGoBack(_ conversation: ConversationViewController) {}
    func conversation(_ conversation: ConversationViewController, say text: String) {}
    func conversationDidDeliverSend(_ conversation: ConversationViewController) {}
    func conversation(_ conversation: ConversationViewController, menuItemsFor message: ChatMessage) -> [UIMenuElement] { [] }
    var conversationCanCheckCode: Bool { false }
    func conversation(_ conversation: ConversationViewController, checkCodeOf person: ChatPerson) {}
}
#endif
