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
                await Self.settle()
                layout()
                let now = try #require(Self.header(of: controller), "the header after \(tab)")
                #expect(now === avatar, "the same avatar view after \(tab)")
                #expect(now.imageForTest === image, "the same bitmap after \(tab)")
                #expect(now.drawsForTest == draws, "no redraw after \(tab): \(now.drawsForTest.dropFirst(draws.count))")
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

    /// A new avatar view for a photo already shown elsewhere, at another size or before its first
    /// layout, shows it in its first frame: no initial, no fade.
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
        #expect(fresh.drawsForTest == ["photo"], "nothing more once laid out: \(fresh.drawsForTest)")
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
