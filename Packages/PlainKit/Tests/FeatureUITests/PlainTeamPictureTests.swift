#if os(iOS)
import BrowserCore
import Foundation
import Testing
import UIKit
@testable import FeatureUI

/// Plain Team's picture is the app icon the person chose (owner, 2026-12-16), following a change
/// of icon without a relaunch; every other person keeps their own picture.
@MainActor
@Suite struct PlainTeamPictureTests {
    final class Icon { var current = AppIconChoice.dawn }

    let team = UUID()
    let friend = UUID()
    let icon = Icon()
    let center = NotificationCenter()

    private func picture() -> PlainTeamPicture {
        let icon = icon
        let picture = PlainTeamPicture(
            currentIcon: { icon.current },
            load: { choice in Self.tile(choice) },
            notifications: center
        )
        picture.accountID = team
        return picture
    }

    /// A one-color stand-in for each icon's preview.
    nonisolated private static func tile(_ choice: AppIconChoice) -> UIImage {
        let colors: [AppIconChoice: UIColor] = [.dawn: .cyan, .night: .blue, .coral: .orange, .paper: .white]
        return UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { context in
            (colors[choice] ?? .black).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
    }

    @Test func plainTeamWearsTheChosenIconAndFollowsAChange() {
        icon.current = .coral
        let picture = picture()
        #expect(picture.icon(for: team) == .coral)
        icon.current = .night
        center.post(name: AppIcons.didChange, object: nil)
        #expect(picture.icon(for: team) == .night)
        #expect(picture.icon == .night)
    }

    @Test func everyoneElseKeepsTheirOwnPicture() {
        let picture = picture()
        #expect(picture.icon(for: friend) == nil)
        #expect(picture.icon(for: nil) == nil)
        #expect(picture.isTeam(account: team.uuidString.lowercased()))
        #expect(!picture.isTeam(account: friend.uuidString))
        // No Plain Team on this server: nobody wears the icon.
        picture.accountID = nil
        #expect(picture.icon(for: team) == nil)
    }

    @Test func theAvatarDrawsTheIconAsAnIconAndFollowsAChange() async throws {
        let picture = picture()
        let view = ChatAvatarView(frame: CGRect(x: 0, y: 0, width: 48, height: 48), teamPicture: picture)
        view.show(ChatPerson(id: team, name: "Plain Team", handle: "plain.team"))
        view.layoutIfNeeded()
        #expect(view.shownIcon == .dawn)
        #expect(abs(view.layer.cornerRadius - 48 * FixedChoices.plainTeamAvatarCornerShare) < 0.01)
        #expect(view.layer.cornerCurve == .continuous)
        #expect(view.initialForTest == nil)

        icon.current = .paper
        center.post(name: AppIcons.didChange, object: nil)
        // The view shows again on the main queue's next turn (`observePhotos`).
        for _ in 0..<50 where view.shownIcon != .paper { await Task.yield() }
        #expect(view.shownIcon == .paper)
        // The new icon's own picture, not the one before.
        for _ in 0..<400 where picture.cached(.paper) == nil || view.imageForTest !== picture.cached(.paper) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(picture.cached(.paper) != nil)
        #expect(view.imageForTest === picture.cached(.paper))
    }

    @Test func aGroupAfterPlainTeamInAReusedViewIsRoundWithItsGlyph() {
        let picture = picture()
        let view = ChatAvatarView(frame: CGRect(x: 0, y: 0, width: 48, height: 48), teamPicture: picture)
        view.show(ChatPerson(id: team, name: "Plain Team", handle: "plain.team"))
        view.layoutIfNeeded()
        let group = ChatSummary(
            id: UUID(), title: "Trail Crew", isGroup: true,
            people: [ChatPerson(id: friend, name: "Ana", handle: "ana"), ChatPerson(id: UUID(), name: "Ben", handle: "ben")],
            preview: "", date: Date()
        )
        view.show(group)
        view.layoutIfNeeded()
        #expect(view.shownIcon == nil)
        #expect(view.imageForTest == nil)
        #expect(abs(view.layer.cornerRadius - 24) < 0.01)
    }

    @Test func aFriendKeepsTheirRoundPictureInAReusedView() {
        let picture = picture()
        let view = ChatAvatarView(frame: CGRect(x: 0, y: 0, width: 48, height: 48), teamPicture: picture)
        view.show(ChatPerson(id: team, name: "Plain Team", handle: "plain.team"))
        view.layoutIfNeeded()
        let photo = Data([0xFF, 0xD8, 0xFF])
        view.show(ChatPerson(id: friend, name: "Ana", handle: "ana", avatar: photo))
        view.layoutIfNeeded()
        #expect(view.shownIcon == nil)
        #expect(view.initialForTest == "A")
        #expect(view.photoKeyForTest == AvatarImages.key(for: photo))
        #expect(abs(view.layer.cornerRadius - 24) < 0.01)
        #expect(view.layer.cornerCurve == .circular)
    }
}
#endif
