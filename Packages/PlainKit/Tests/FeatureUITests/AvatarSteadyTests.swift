#if canImport(UIKit)
import BrowserCore
import Foundation
import Messages
import Testing
import UIKit
@testable import FeatureUI

/// An avatar already on screen never redraws when nothing about its photo changed (owner,
/// TestFlight 2026-12-18: the chat's photo stuttered going to and from Info's Media tab, and a
/// pinned chat's photo redrew when it was dropped in a new place). "Redraws" is any change of the
/// picture: the initial or glyph showing again, the photo set again, or a crossfade.
@MainActor @Suite(.serialized) struct AvatarSteadyTests: ChatGalleryTestSupport {
    /// Info's header: Links and back to Media keep the very view and bitmap, with no draw between.
    @Test func infoTabsKeepTheHeadersPhoto() async throws {
        let model = MessagesFixtureModel(.standard)
        let ana = MessagesFixtureModel.id(1)
        let photo = try Self.photo(for: ana)
        defer { ProfilePhotos.shared.put(nil, for: ana.uuidString); try? FileManager.default.removeItem(at: photo.url) }
        let container = UIViewController()
        let state = ChatInfoState(model: model, conversation: MessagesFixtureModel.Conversation.ana)
        let controller = ChatInfoViewController(state: state, host: StubHost(), onFold: nil)
        try await withWindow(root: container) { _ in
            embedChild(controller, in: container)
            defer { removeChild(controller) }
            let layout = {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }
            try await untilEachTurn("the header shows Ana's photo") {
                layout()
                return Self.header(of: controller)?.imageForTest != nil
            }
            await Self.settle()
            let avatar = try #require(Self.header(of: controller))
            let image = avatar.imageForTest
            let draws = avatar.drawsForTest

            for tab in [ChatGalleryTab.links, .media, .files, .media] {
                controller.pickForTest(tab)
                layout()
                let moving = try #require(Self.header(of: controller), "the header at \(tab)'s switch")
                #expect(moving.animationsForTest.isEmpty, "nothing animates on the photo at \(tab)'s switch: \(moving.animationsForTest)")
                await Self.settle()
                layout()
                // The layout's change rebuilds the visible cells (UIKit's), so the header's view
                // may be a new one: what shows must not change. The same bitmap, set once with no
                // fade, and nothing animating on it.
                let now = try #require(Self.header(of: controller), "the header after \(tab)")
                #expect(now.imageForTest === image, "the same bitmap after \(tab)")
                let shown = now === avatar ? Array(now.drawsForTest.dropFirst(draws.count)) : now.drawsForTest
                #expect(shown == (now === avatar ? [] : ["photo"]), "no redraw after \(tab): \(shown)")
                #expect(now.animationsForTest.isEmpty, "nothing animating after \(tab): \(now.animationsForTest)")
            }
        }
    }

    /// A pinned chat moved (the drop's commit; here VoiceOver's Move After, the same commit): every
    /// tile keeps its view and bitmap, with no draw, through the model's answer and the hold's end.
    @Test func aPinnedMoveKeepsEveryPhoto() async throws {
        let model = MessagesFixtureModel(.standard)
        let people = (0..<3).map { ChatPerson(id: MessagesFixtureModel.id(950 + $0), name: "P\($0) Person", handle: "p\($0)") }
        var photos: [ProfilePhotoFile] = []
        for person in people { photos.append(try Self.photo(for: person.id)) }
        defer {
            for (person, photo) in zip(people, photos) {
                ProfilePhotos.shared.put(nil, for: person.id.uuidString)
                try? FileManager.default.removeItem(at: photo.url)
            }
        }
        model.conversations = people.enumerated().map { index, person in
            ChatSummary(id: MessagesFixtureModel.id(960 + index), title: person.name, isGroup: false, people: [person], preview: "",
                        date: Date(timeIntervalSince1970: 1_796_472_000 - Double(index) * 60), isPinned: true)
        }
        let controller = ConversationListViewController(model: model, host: StubListHost())
        try await withWindow(root: controller) { _ in
            if !controller.hasDrawnForTest { controller.viewDidAppear(false) }
            try await untilEachTurn("every pinned face shows its photo") {
                controller.view.layoutIfNeeded()
                return controller.pinnedTilesForTest.count == 3 && controller.pinnedTilesForTest.allSatisfy { $0.avatarForTest.imageForTest != nil }
            }
            await Self.settle()
            let before = controller.pinnedTilesForTest.map { ($0.avatarForTest, $0.avatarForTest.imageForTest, $0.avatarForTest.drawsForTest) }

            let action = try #require(controller.pinnedTilesForTest[0].accessibilityCustomActions?.first)
            #expect(action.actionHandler?(action) == true)
            // The model's answer, then the drop's hold lapsing (`messagesPinMoveHold`, the
            // product's own window: nothing reports its end, and the check is that nothing redraws).
            await Self.settle()
            try await Task.sleep(for: .seconds(FixedChoices.messagesPinMoveHold + 0.5))
            await Self.settle()
            controller.view.layoutIfNeeded()

            let after = controller.pinnedTilesForTest
            #expect(after.compactMap(\.chatID) == [MessagesFixtureModel.id(961), MessagesFixtureModel.id(960), MessagesFixtureModel.id(962)])
            for (view, image, draws) in before {
                #expect(after.contains { $0.avatarForTest === view }, "the same avatar view")
                #expect(view.imageForTest === image, "the same bitmap")
                #expect(view.drawsForTest == draws, "no redraw: \(view.drawsForTest.dropFirst(draws.count))")
            }
        }
    }

    /// A held pinned chat: the press dims it, and the hold that lifts its face (the menu's
    /// preview, which a drag then carries) undims it first, so the face lifted is the face that
    /// rests, and the drop lands the same picture. Letting go shows it whole again.
    @Test func theLiftedFaceIsTheRestingFace() async throws {
        let model = MessagesFixtureModel(.standard)
        let person = ChatPerson(id: MessagesFixtureModel.id(980), name: "Kai Mora", handle: "kai")
        let photo = try Self.photo(for: person.id)
        defer { ProfilePhotos.shared.put(nil, for: person.id.uuidString); try? FileManager.default.removeItem(at: photo.url) }
        model.conversations = (0..<2).map { index in
            ChatSummary(id: MessagesFixtureModel.id(985 + index), title: "Kai Mora", isGroup: false, people: [person], preview: "",
                        date: Date(timeIntervalSince1970: 1_796_472_000 - Double(index) * 60), isPinned: true)
        }
        let controller = ConversationListViewController(model: model, host: StubListHost())
        try await withWindow(root: controller) { _ in
            if !controller.hasDrawnForTest { controller.viewDidAppear(false) }
            try await untilEachTurn("the pinned faces") {
                controller.view.layoutIfNeeded()
                return controller.pinnedTilesForTest.count == 2
            }
            let tile = try #require(controller.pinnedTilesForTest.first)
            tile.isHighlighted = true
            #expect(tile.alpha < 1, "a press dims the tile")
            let menu = try #require(tile.interactions.compactMap { $0 as? UIContextMenuInteraction }.first)
            let delegate = try #require(menu.delegate)
            let configuration = try #require(delegate.contextMenuInteraction(menu, configurationForMenuAtLocation: .zero))
            let preview = delegate.contextMenuInteraction?(menu, configuration: configuration,
                                                           highlightPreviewForItemWithIdentifier: configuration.identifier)
            // A still copy of the face, on the face: UIKit hides the view a menu lifts, and a carry
            // takes the face out from under the menu as it closes.
            #expect(preview?.view !== tile.avatarView)
            #expect(preview?.target.container === tile.avatarView)
            #expect(tile.alpha == 1, "the lifted face is not the pressed, dimmed one: \(tile.alpha)")
            tile.isHighlighted = false
            #expect(tile.alpha == 1)
        }
    }

    /// A carried pinned chat is the tile itself from hold to place (fix-pinned-drop-fade): it never
    /// fades, its face stays its photo, and after the let-go it rests in its new place at full
    /// size, with its name back (owner, TestFlight 2026-12-18: the dropped photo blinked pale).
    @Test func aCarriedTileLandsWithoutAFade() async throws {
        let model = MessagesFixtureModel(.standard)
        let person = ChatPerson(id: MessagesFixtureModel.id(990), name: "Ivo Sand", handle: "ivo")
        let photo = try Self.photo(for: person.id)
        defer { ProfilePhotos.shared.put(nil, for: person.id.uuidString); try? FileManager.default.removeItem(at: photo.url) }
        model.conversations = (0..<3).map { index in
            ChatSummary(id: MessagesFixtureModel.id(993 + index), title: "Ivo Sand", isGroup: false, people: [person], preview: "",
                        date: Date(timeIntervalSince1970: 1_796_472_000 - Double(index) * 60), isPinned: true)
        }
        let controller = ConversationListViewController(model: model, host: StubListHost())
        try await withWindow(root: controller) { _ in
            if !controller.hasDrawnForTest { controller.viewDidAppear(false) }
            try await untilEachTurn("the pinned photos") {
                controller.view.layoutIfNeeded()
                return controller.pinnedTilesForTest.count == 3 && controller.pinnedTilesForTest.allSatisfy { $0.avatarForTest.imageForTest != nil }
            }
            let cell = try #require(controller.pinnedCellForTest)
            let tiles = controller.pinnedTilesForTest
            let first = tiles[0], last = tiles[2]
            let face = first.avatarForTest.imageForTest
            let start = first.center, end = last.center
            cell.carryForTest(from: start, through: [
                CGPoint(x: start.x + 20, y: start.y), CGPoint(x: (start.x + end.x) / 2, y: start.y), end,
            ])
            #expect(first.alpha == 1, "the carried tile never fades: \(first.alpha)")
            #expect(first.superview != nil && first.window != nil, "the tile itself lands")
            #expect(first.avatarForTest.imageForTest === face, "the same photo, never redrawn")
            try await untilEachTurn("the landing") {
                controller.view.layoutIfNeeded()
                return !cell.isCarryingForTest
            }
            #expect(controller.pinnedTilesForTest.last === first, "it rests last")
            #expect(first.avatarForTest.transform == .identity, "at its resting size")
            #expect(first.alpha == 1)
            #expect(model.conversations.first { $0.id == first.chatID }?.pinOrder == 2, "the new order is the account's")
        }
    }

    /// A new avatar view for a photo already shown elsewhere, at another size or before its first
    /// layout, shows it in its first frame: no initial, no fade. A view that wants the photo's own
    /// size may then take the sharper decode of the same photo in place, never through the
    /// initial or a fade.
    @Test(arguments: [CGFloat(0), 30, 40, 64, 72])
    func aPhotoAlreadyShownShowsAtOnce(_ side: CGFloat) async throws {
        let person = ChatPerson(id: MessagesFixtureModel.id(970), name: "Rae Lin", handle: "rae")
        let photo = try Self.photo(for: person.id)
        defer { ProfilePhotos.shared.put(nil, for: person.id.uuidString); try? FileManager.default.removeItem(at: photo.url) }
        // Shown first in a row, laid out at 40 points.
        let row = ChatAvatarView(frame: CGRect(x: 0, y: 0, width: 40, height: 40))
        row.show(person)
        try await untilEachTurn("the row's photo") { row.imageForTest != nil }

        let fresh = ChatAvatarView(frame: CGRect(x: 0, y: 0, width: side, height: side))
        fresh.show(person)
        #expect(fresh.imageForTest != nil, "the photo in the first frame at \(side) pt")
        #expect(fresh.drawsForTest == ["photo"], "set once, no fade: \(fresh.drawsForTest)")
        fresh.frame = CGRect(x: 0, y: 0, width: 72, height: 72)
        fresh.layoutIfNeeded()
        fresh.show(person)
        await Self.settle()
        #expect(fresh.imageForTest != nil)
        #expect(fresh.drawsForTest.allSatisfy { $0 == "photo" }, "never the initial, never a fade: \(fresh.drawsForTest)")
        // At 72 points it wants the photo's own size: a row's smaller decode never stays.
        try await untilEachTurn("the sharper decode at 72 pt") {
            guard let image = fresh.imageForTest else { return false }
            return Int((image.size.width * image.scale).rounded()) >= FixedChoices.profilePhotoSide
        }
    }

    /// A face laid out before it joins a window (the seen faces' gliding copies) still moves with
    /// the animation that moves it: only a first layout in place is kept still.
    @Test func aFaceLaidOutBeforeItsWindowStillGlides() async throws {
        let person = ChatPerson(id: MessagesFixtureModel.id(990), name: "Ola Berg", handle: "ola")
        let face = ChatAvatarView(frame: CGRect(x: 0, y: 0, width: 24, height: 24))
        face.show(person)
        face.layoutIfNeeded()
        let root = UIViewController()
        try await withWindow(root: root) { _ in
            root.view.addSubview(face)
            UIView.animate(withDuration: 0.3) { face.frame = CGRect(x: 100, y: 100, width: 24, height: 24) }
            #expect(face.animationsForTest.contains("position"), "the glide: \(face.animationsForTest)")
            face.removeFromSuperview()
        }
    }

    // MARK: Helpers

    /// A made-up photo for `account`, where every avatar looks.
    private static func photo(for account: UUID) throws -> ProfilePhotoFile {
        let data = try #require(FixturePhotos.portrait(hue: 0.3))
        let url = FileManager.default.temporaryDirectory.appending(path: "avatar-steady-\(account.uuidString).jpg")
        try data.write(to: url)
        let file = ProfilePhotoFile(url: url, id: "avatar-steady-\(account.uuidString)")
        ProfilePhotos.shared.put(file, for: account.uuidString)
        return file
    }

    /// The avatar in Info's header row.
    private static func header(of controller: ChatInfoViewController) -> ChatAvatarView? {
        guard let cell = controller.collectionView.cellForItem(at: IndexPath(item: 0, section: 0)) else { return nil }
        return avatars(in: cell).first
    }

    private static func avatars(in view: UIView) -> [ChatAvatarView] {
        if let avatar = view as? ChatAvatarView { return [avatar] }
        return view.subviews.flatMap(avatars(in:))
    }

    /// A few main turns and a little time: decodes, crossfades and the model's answers land. Only
    /// before checks that nothing redrew: a slow Mac makes them pass, never fail.
    private static func settle() async {
        for _ in 0..<4 {
            try? await Task.sleep(for: .milliseconds(150))
            await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        }
    }
}

#if DEBUG
@MainActor
private final class StubListHost: ConversationListHost {
    func listOpen(_ conversation: UUID) {}
    func listNewMessage() {}
    func listDone() {}
    func listAddFriend() {}
    func listShowPassport() {}
    func listStartFresh() {}
    func listUseAnotherDevice() {}
    func listScanJoinCode() {}
    func listShowRequests() {}
    func listMenuItems(for conversation: UUID) -> [UIMenuElement] { [] }
    var listShowsDone: Bool { false }
    var listCanAddFriend: Bool { true }
    var listCanShowPassport: Bool { false }
}
#endif
#endif
