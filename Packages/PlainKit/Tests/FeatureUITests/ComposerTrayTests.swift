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

    /// The chat on a phone, tall, or with `room` points from its header to the composer's foot
    /// (measured: what the header and the edges take differs between the phones).
    private func chat(room: CGFloat? = nil, withRows: Bool = false) async throws -> (ConversationViewController, UIWindow) {
        let model = MessagesFixtureModel(withRows ? .media : .standard, sendDelay: .seconds(600))
        let controller = ConversationViewController(
            conversation: withRows ? MessagesFixtureModel.MediaConversation.ivy : conversation, model: model, host: TrayHost()
        )
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        if let room {
            for _ in 0..<2 {
                window.frame.size.height += room - (controller.composer.frame.maxY - controller.header.frame.maxY)
                window.layoutIfNeeded()
            }
            try #require(abs(controller.composer.frame.maxY - controller.header.frame.maxY - room) < 1)
        }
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
        #expect(height(150) == 72)
        #expect((40..<56).contains(height(120)), "an iPhone 17 on its side: the field first")
        #expect(height(0) == 40)
        #expect(ComposerTraySize.height(room: 316, line: 47.7) == 101, "larger text needs more of it for the chat")
    }

    /// On a phone on its side with the keyboard up: the field was half under the keyboard
    /// (seen in pictures, 2026-12-23).
    @Test func theFieldStaysInSight() async throws {
        let (controller, window) = try await chat(room: 120)
        defer { window.isHidden = true }
        let foot = controller.composer.frame.maxY
        controller.composer.addAttachments([draft(.video)])
        for _ in 0..<2 { controller.view.setNeedsLayout(); controller.view.layoutIfNeeded() }
        #expect(abs(controller.composer.frame.maxY - foot) < 1)
        #expect(controller.composer.frame.minY >= controller.header.frame.maxY - 1, "and all of the tray is under the header")
        controller.composer.text = "one\ntwo\nthree\nfour"
        for _ in 0..<2 { controller.view.setNeedsLayout(); controller.view.layoutIfNeeded() }
        #expect(abs(controller.composer.frame.maxY - foot) < 1, "a long draft too")
    }

    /// The places come up with the chat's move, never at once over the last picture.
    @Test func theTrayFadesIn() async throws {
        let (controller, window) = try await chat()
        defer { window.isHidden = true }
        controller.composer.addAttachments([draft(.video)])
        let tray = try #require(all(controller.composer, "chat.composer.tray").first)
        let comes = try #require(tray.layer.animation(forKey: ChatComposerView.trayComes) as? CABasicAnimation)
        #expect(comes.fromValue as? Int == 0)
        #expect(tray.alpha == 1)
    }

    /// Lines added to the draft take room from the chat, never from the tile.
    @Test func aLongerDraftLeavesTheTileAlone() async throws {
        let (controller, window) = try await chat(room: 240)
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
        for room in [500, 240, 150] as [CGFloat] {
            for aspect in [0.3, 0.5625, 1, 1.78, 4] {
                let (controller, window) = try await chat(room: room)
                defer { window.isHidden = true }
                let composer = controller.composer, item = draft(.video, aspect: aspect)
                composer.addAttachments([item])
                controller.view.layoutIfNeeded()
                controller.view.layoutIfNeeded()
                let tile = try #require(composer.trayTile(of: item.id)), cross = try #require(all(composer, "chat.composer.tray.remove").first)
                #expect(room == 500 ? tile.bounds.height == 112 : room == 150 ? tile.bounds.height == 72 : (73..<112).contains(tile.bounds.height), "\(room), \(aspect): \(tile.bounds)")
                #expect(cross.bounds.size == CGSize(width: 44, height: 44))
                let frame = composer.convert(cross.bounds, from: cross), middle = composer.convert(CGPoint(x: tile.bounds.midX, y: tile.bounds.midY), from: tile)
                #expect(!frame.contains(middle), "\(room), \(aspect): \(frame), \(middle)")
                #expect(composer.hitTest(middle, with: nil) === tile)
                // Just past the tile's corner it is still the ×.
                let corner = composer.convert(CGPoint(x: tile.bounds.maxX + 4, y: tile.bounds.minY + 10), from: tile)
                #expect(composer.hitTest(corner, with: nil) === cross)
            }
        }
    }

    /// A low tile (a phone on its side with the keyboard up): play, then ×, side by side in the
    /// middle of the height, nothing else on the picture, and touch areas that never overlap.
    @Test func aLowTileHasItsOwnFace() async throws {
        func labels(_ view: UIView) -> [UILabel] { ((view as? UILabel).map { [$0] } ?? []) + view.subviews.flatMap(labels) }
        func plate(_ view: UIView) -> UIView? {
            view.backgroundColor == UIColor.black.withAlphaComponent(FixedChoices.messagesSendingCancelShade) ? view : view.subviews.lazy.compactMap(plate).first
        }
        for kind in [.video, .photo] as [ChatAttachmentDraft.Kind] {
            for aspect in [0.3, 0.5625, 1, 1.78, 4] {
                let (controller, window) = try await chat(room: 120)
                defer { window.isHidden = true }
                let composer = controller.composer, item = draft(kind, aspect: aspect)
                composer.addAttachments([item])
                for _ in 0..<2 { controller.view.setNeedsLayout(); controller.view.layoutIfNeeded() }
                let tile = try #require(composer.trayTile(of: item.id)), cross = try #require(all(composer, "chat.composer.tray.remove").first)
                #expect((40..<56).contains(tile.bounds.height) && tile.bounds.width >= 84, "\(aspect): \(tile.bounds)")
                let touch = tile.convert(cross.bounds, from: cross), disc = try #require(plate(cross))
                #expect(touch == CGRect(x: tile.bounds.maxX - 44, y: 0, width: 44, height: tile.bounds.height), "\(aspect): \(touch)")
                let shut = tile.convert(disc.bounds, from: disc)
                #expect(abs(shut.midY - tile.bounds.midY) < 1)
                #expect(labels(tile).allSatisfy { $0.isHidden || $0.alpha == 0 }, "no length")
                let play = plate(tile)
                #expect((play != nil) == (kind == .video))
                if let play {
                    let sign = tile.convert(play.bounds, from: play)
                    #expect(abs(sign.midY - tile.bounds.midY) < 1 && sign.minX >= 0)
                    #expect(shut.minX - sign.maxX >= 8 && !touch.intersects(sign))
                }
                func hit(_ x: CGFloat) -> UIView? { composer.hitTest(composer.convert(CGPoint(x: x, y: tile.bounds.midY), from: tile), with: nil) }
                #expect(hit(tile.bounds.midX) === tile && hit(4) === tile && hit(touch.minX + 2) === cross && hit(touch.maxX - 2) === cross)
            }
        }
    }

    /// The face changes with the room, both ways.
    @Test func theFaceFollowsTheRoom() async throws {
        let (controller, window) = try await chat(room: 120)
        defer { window.isHidden = true }
        let item = draft(.video)
        controller.composer.addAttachments([item])
        for _ in 0..<2 { controller.view.setNeedsLayout(); controller.view.layoutIfNeeded() }
        let tile = try #require(controller.composer.trayTile(of: item.id)), cross = try #require(all(controller.composer, "chat.composer.tray.remove").first)
        #expect(tile.isLow)
        window.frame.size.height += 380
        for _ in 0..<3 { controller.view.setNeedsLayout(); controller.view.layoutIfNeeded() }
        #expect(!tile.isLow && tile.bounds.height == 112 && cross.bounds.size == CGSize(width: 44, height: 44))
        window.frame.size.height -= 380
        for _ in 0..<3 { controller.view.setNeedsLayout(); controller.view.layoutIfNeeded() }
        #expect(tile.isLow && cross.bounds.height == tile.bounds.height, "low \(tile.isLow), tile \(tile.bounds), × \(cross.bounds), window \(window.bounds), view \(controller.view.bounds), header \(controller.header.frame), composer \(controller.composer.frame)")
    }

    /// The keyboard rises where it leaves the history nothing: a picture of the rows goes up with
    /// it, and is gone after. Without a move there is none, nor where the history keeps room.
    @Test func theRowsRideOutWithTheKeyboard() async throws {
        let (controller, window) = try await chat(room: 500, withRows: true)
        defer { window.isHidden = true }
        controller.composer.addAttachments([draft(.video)])
        func lay() { for _ in 0..<3 { controller.view.setNeedsLayout(); controller.view.layoutIfNeeded() } }
        lay()
        // The rows are on screen: there is something to take a picture of.
        try await untilEachTurn("the rows show", seconds: 10) { 
            controller.collectionView.layoutIfNeeded()
            return !controller.collectionView.visibleCells.isEmpty
        }
        CATransaction.flush()
        let before = controller.view.subviews.count
        UIView.animate(withDuration: 0.2) { window.frame.size.height -= 100; lay() }
        #expect(controller.view.subviews.count == before, "there is room left")
        UIView.animate(withDuration: 0.2) { window.frame.size.height -= 280; lay() }
        #expect(controller.collectionView.bounds.height < 44 && controller.view.subviews.count == before + 1)
        try await untilEachTurn("the picture is gone", seconds: 10) { controller.view.subviews.count == before }
        window.frame.size.height += 380
        lay()
        window.frame.size.height -= 380
        lay()
        #expect(controller.view.subviews.count == before, "no move, no picture")
        window.frame.size.height += 380
        lay()
        CATransaction.flush()
        UIView.animate(withDuration: 0.2) { window.frame.size.height -= 380; lay() }
        #expect(controller.view.subviews.count == before + 1)
        // As a message covers (`revoke`).
        controller.dropLeavingRows()
        #expect(controller.view.subviews.count == before, "nothing covered shows in a picture")
    }

    /// Play and × stand on the same dark disc, Play's the larger, whatever the tile's size.
    @Test func playAndTheCrossAreOneFamily() async throws {
        func discs(_ view: UIView) -> [CGFloat] {
            let dark = view.backgroundColor == UIColor.black.withAlphaComponent(FixedChoices.messagesSendingCancelShade)
            return (dark ? [view.bounds.width] : []) + view.subviews.flatMap(discs)
        }
        for room in [500, 150, 120] as [CGFloat] {
            let (controller, window) = try await chat(room: room)
            defer { window.isHidden = true }
            let item = draft(.video)
            controller.composer.addAttachments([item])
            for _ in 0..<2 { controller.view.setNeedsLayout(); controller.view.layoutIfNeeded() }
            #expect(discs(try #require(controller.composer.trayTile(of: item.id)?.superview)).sorted() == [24, room == 120 ? 28 : 34], "\(room)")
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

    // In a package test UIKit never finishes a presentation (`ConversationPinTests`), so what the
    // viewer is given and what stays behind it are tested here; that it opens, plays, closes and
    // that Send goes right after is `VideoViewerTests`' (PlainUITests).

    private func opened(_ controller: ConversationViewController, _ id: UUID) throws -> MediaViewerController {
        controller.composer.onOpenPicked(id)
        let viewer = try #require(controller.presentedViewController as? MediaViewerController)
        viewer.loadViewIfNeeded()
        return viewer
    }

    /// The same viewer, on the picked file itself, with nothing a message has: no title, no Save,
    /// no Share. The words and the tray are as they were after it.
    @Test func aPickedVideoOpensAsItIsAndLeavesTheDraftAlone() async throws {
        let folder = try ChatVideoTests.Folder()
        let file = try folder.write("clip.mp4", Data([1]))
        let (controller, window) = try await chat()
        defer { window.isHidden = true }
        let film = draft(.video, file, aspect: 16.0 / 9), photo = draft(.photo, try folder.picture("still.jpg", .jpeg), aspect: 1.5)
        controller.composer.text = "Look"
        controller.composer.addAttachments([film, draft(.file, aspect: nil), photo, draft(.video, aspect: nil, isReading: true)])
        controller.view.layoutIfNeeded()
        let before = controller.composer.attachments
        let viewer = try opened(controller, film.id)
        #expect(viewer.showsPicked && viewer.messages == [film.id, photo.id], "a file and one still read are not in it")
        #expect(viewer.barForTest == ["viewer.close"])
        #expect(viewer.file(of: MediaViewerItem(media: ChatMedia(id: "", index: 0, kind: .video, aspect: 1), message: film.id, sender: "", date: Date(), isPicked: true)) == file, "no copy")
        viewer.closeNow()
        #expect(controller.composer.text == "Look" && controller.composer.attachments == before)
        #expect(controller.composer.alpha == 1)
        #expect(controller.composer.trayTile(of: film.id)?.superview?.alpha == 1, "its tile is back")
        withExtendedLifetime(folder) {}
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
        let viewer = try opened(controller, photo.id)
        late.isReading = false
        controller.composer.fillAttachment(late, picture: nil)
        #expect(controller.composer.attachments.count == 2, "still there")
        viewer.closeNow()
        withExtendedLifetime(folder) {}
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
