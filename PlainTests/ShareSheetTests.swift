import Messages
import MessagesCore
import UIKit
import XCTest

/// The Share extension's sheet (docs/state-rules.md, "Messages: notifications and sharing"), laid
/// out in the host app: an extension cannot be loaded into a test. With
/// `/tmp/plain-msg-push-captures` present (a simulator run), each state is also written there as
/// a picture, for the design check.
@MainActor
final class ShareSheetTests: XCTestCase {
    private final class Source: ShareSource, @unchecked Sendable {
        var result: ShareSession.State
        var sent: [(HandoffRecord.Content, [ShareTarget])] = []
        var saved: [HandoffRecord.Content] = []
        /// Why a pick fails, by its title; a pick not named is sent.
        var failing: [String: ShareFailure] = [:]
        var saveFails = false
        init(_ result: ShareSession.State) { self.result = result }
        func state() -> ShareSession.State { result }
        func send(_ content: HandoffRecord.Content, to targets: [ShareTarget]) -> ShareResult {
            sent.append((content, targets))
            return ShareResult(
                sent: targets.filter { failing[$0.title] == nil },
                failed: targets.compactMap { t in failing[t.title].map { .init(target: t, reason: $0) } }
            )
        }
        func saveForLater(_ content: HandoffRecord.Content) throws {
            if saveFails { throw CocoaError(.fileWriteOutOfSpace) }
            saved.append(content)
        }
        func avatar(named name: String) -> Data? { nil }
    }

    private static func id(_ n: UInt8) -> ID16 { ID16(Data(repeating: n, count: 16))! }
    private static let targets = [
        ShareTarget(id: id(1), title: "Ana Morales", detail: "@ana", avatar: nil, isGroup: false),
        ShareTarget(id: id(2), title: "Trip to Lisbon", detail: "4 people", avatar: nil, isGroup: true),
        ShareTarget(id: id(3), title: "Leo", detail: "@leo.k", avatar: nil, isGroup: false),
        ShareTarget(id: id(4), title: "Mamá", detail: "@carmen", avatar: nil, isGroup: false),
    ]
    private static let link = HandoffRecord.Content(
        url: URL(string: "https://www.example.com/articles/the-long-way-home"), title: "The long way home", text: nil
    )

    private var window: UIWindow?

    override func tearDown() {
        window?.isHidden = true
        window = nil
    }

    /// The sheet in a window of its own, at a phone's size, loaded and laid out.
    private func sheet(
        _ state: ShareSession.State, input: HandoffRecord.Content = link, size: CGSize = CGSize(width: 393, height: 640),
        style: UIUserInterfaceStyle = .light, category: UIContentSizeCategory = .large
    ) async throws -> (ShareViewController, Source) {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let source = Source(state)
        let controller = ShareViewController()
        controller.source = source
        controller.input = input
        controller.close = { _ in }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.overrideUserInterfaceStyle = style
        window.traitOverrides.preferredContentSizeCategory = category
        window.rootViewController = controller
        window.windowLevel = .alert
        window.isHidden = false
        self.window = window
        await controller.loading?.value
        window.layoutIfNeeded()
        return (controller, source)
    }

    private func capture(_ name: String) {
        // A capture run (`TEST_RUNNER_PLAIN_CAPTURE=1`) writes to the app's own temporary folder,
        // read back with `simctl get_app_container` (a simulator app cannot always write to the
        // host's /tmp); otherwise the host's /tmp folder, when it exists.
        var folder = "/tmp/plain-msg-push-captures"
        if ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1" {
            folder = NSTemporaryDirectory() + "plain-share-captures"
            try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        guard let window, FileManager.default.fileExists(atPath: folder) else { return }
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        try? image.pngData()?.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
    }

    func testReadySendsOneRecordPerPickAndNamesTheOutcome() async throws {
        let (sheet, source) = try await sheet(.ready(Self.targets))
        XCTAssertFalse(sheet.table.isHidden)
        XCTAssertEqual(sheet.table.numberOfRows(inSection: ShareViewController.targetsSection), 4)
        XCTAssertEqual(sheet.sendButton.configuration?.title, "Send")
        XCTAssertFalse(sheet.sendButton.isEnabled, "nothing picked: Send is off")
        XCTAssertTrue(sheet.status.isHidden)
        capture("share-ready")

        sheet.tableView(sheet.table, didSelectRowAt: IndexPath(row: 0, section: ShareViewController.targetsSection))
        XCTAssertEqual(sheet.sendButton.configuration?.title, "Send to Ana")
        XCTAssertTrue(sheet.sendButton.isEnabled)
        sheet.tableView(sheet.table, didSelectRowAt: IndexPath(row: 2, section: ShareViewController.targetsSection))
        XCTAssertEqual(sheet.sendButton.configuration?.title, "Send to 2")
        XCTAssertEqual(sheet.sendButton.accessibilityLabel, "Send separately to Ana Morales and Leo")
        window?.layoutIfNeeded()
        // Cancel and Send stay inside the header, whatever the title's length.
        let bounds = sheet.view.bounds
        XCTAssertTrue(bounds.contains(sheet.sendButton.convert(sheet.sendButton.bounds, to: sheet.view)))
        XCTAssertTrue(bounds.contains(sheet.cancelButton.convert(sheet.cancelButton.bounds, to: sheet.view)))
        // The picked rows' checks finish their symbol change.
        try await Task.sleep(for: .milliseconds(500))
        capture("share-picked")

        sheet.send()
        sheet.send() // a second tap while the first is being written sends nothing more
        await sheet.sendTask?.value
        XCTAssertEqual(source.sent.count, 1)
        XCTAssertEqual(source.sent.first?.0, Self.link)
        XCTAssertEqual(source.sent.first?.1.map(\.title), ["Ana Morales", "Leo"])
        XCTAssertTrue(sheet.table.isHidden && sheet.sendButton.isHidden && sheet.cancelButton.isHidden, "the outcome stands alone")
        XCTAssertFalse(sheet.status.isHidden)
        window?.layoutIfNeeded()
        capture("share-done")
    }

    /// A long note never cuts the shared text's link (review M7): the note gives way, and the
    /// line under it says so.
    func testALongNoteIsShortenedAndTheLinkStaysWhole() async throws {
        let shared = "Read this: https://www.example.com/articles/the-long-way-home"
        let (sheet, source) = try await sheet(.ready(Self.targets), input: HandoffRecord.Content(url: nil, text: shared))
        XCTAssertTrue(sheet.noteLine.isHidden)
        sheet.note.text = String(repeating: "word ", count: 1000)
        sheet.fitNote()
        XCTAssertFalse(sheet.noteLine.isHidden, "the cut is said")
        XCTAssertLessThanOrEqual((sheet.note.text ?? "").unicodeScalars.count, sheet.noteRoom)
        sheet.tableView(sheet.table, didSelectRowAt: IndexPath(row: 0, section: ShareViewController.targetsSection))
        sheet.send()
        await sheet.sendTask?.value
        let text = try XCTUnwrap(source.sent.first?.0.text)
        XCTAssertTrue(text.hasSuffix(shared), "the shared text and its link are whole")
        XCTAssertLessThanOrEqual(text.unicodeScalars.count, MessagesRules.maxTextScalars)
    }

    func testSignedOutOffersSaveForLaterOnly() async throws {
        let (sheet, _) = try await sheet(.signedOut)
        XCTAssertTrue(sheet.table.isHidden && sheet.sendButton.isHidden)
        XCTAssertFalse(sheet.status.isHidden)
        XCTAssertFalse(sheet.cancelButton.isHidden)
        capture("share-signed-out")
    }

    func testAFailedSaveForLaterSaysSoAndOffersItAgain() async throws {
        let (sheet, source) = try await sheet(.signedOut)
        source.saveFails = true
        sheet.saveForLater()
        await sheet.sendTask?.value
        XCTAssertTrue(sheet.saveFailed)
        XCTAssertFalse(sheet.status.isHidden && sheet.cancelButton.isHidden)
        window?.layoutIfNeeded()
        capture("share-save-failed")
        source.saveFails = false
        sheet.saveForLater()
        await sheet.sendTask?.value
        XCTAssertEqual(source.saved.count, 1)
    }

    func testASignOutDuringSendShowsSignedOut() async throws {
        let (sheet, source) = try await sheet(.ready(Self.targets))
        source.failing = ["Ana Morales": .signedOut]
        sheet.tableView(sheet.table, didSelectRowAt: IndexPath(row: 0, section: ShareViewController.targetsSection))
        sheet.send()
        await sheet.sendTask?.value
        XCTAssertTrue(sheet.table.isHidden && sheet.sendButton.isHidden)
        XCTAssertFalse(sheet.status.isHidden)
        XCTAssertTrue(sheet.notice.isHidden)
    }

    func testAPartialSendNamesTheFailedChatAndKeepsItPicked() async throws {
        let (sheet, source) = try await sheet(.ready(Self.targets))
        source.failing = ["Leo": .notSaved, "Trip to Lisbon": .conversationGone]
        for row in [0, 1, 2] {
            sheet.tableView(sheet.table, didSelectRowAt: IndexPath(row: row, section: ShareViewController.targetsSection))
        }
        sheet.send()
        await sheet.sendTask?.value
        // The sheet stays: the gone chat leaves the list, the unsaved one stays picked for Send.
        XCTAssertFalse(sheet.notice.isHidden)
        XCTAssertEqual(sheet.notice.label.text, ShareTargets.outcome(ShareResult(
            sent: [Self.targets[0]],
            failed: [.init(target: Self.targets[1], reason: .conversationGone), .init(target: Self.targets[2], reason: .notSaved)]
        )))
        XCTAssertEqual(sheet.table.numberOfRows(inSection: ShareViewController.targetsSection), 3)
        XCTAssertEqual(sheet.sendButton.configuration?.title, "Send to Leo")
        XCTAssertTrue(sheet.sendButton.isEnabled && !sheet.cancelButton.isHidden)
        window?.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(500))
        capture("share-partial")

        // Send again: only the failed pick goes, and the sheet closes on its outcome.
        source.failing = [:]
        sheet.send()
        await sheet.sendTask?.value
        XCTAssertEqual(source.sent.last?.1.map(\.title), ["Leo"])
        XCTAssertTrue(sheet.table.isHidden && sheet.notice.isHidden)
    }

    func testAGoneChatWithTheRestSentClosesOnTheOutcome() async throws {
        let (sheet, source) = try await sheet(.ready(Self.targets))
        source.failing = ["Trip to Lisbon": .conversationGone]
        for row in [0, 1] {
            sheet.tableView(sheet.table, didSelectRowAt: IndexPath(row: row, section: ShareViewController.targetsSection))
        }
        sheet.send()
        await sheet.sendTask?.value
        XCTAssertTrue(sheet.table.isHidden && sheet.cancelButton.isHidden)
        XCTAssertFalse(sheet.status.isHidden)
        window?.layoutIfNeeded()
        capture("share-gone-rest-sent")
    }

    func testAGoneChatAloneKeepsTheSheetOpen() async throws {
        let (sheet, source) = try await sheet(.ready(Self.targets))
        source.failing = ["Ana Morales": .conversationGone]
        sheet.tableView(sheet.table, didSelectRowAt: IndexPath(row: 0, section: ShareViewController.targetsSection))
        sheet.send()
        await sheet.sendTask?.value
        XCTAssertFalse(sheet.notice.isHidden)
        XCTAssertEqual(sheet.table.numberOfRows(inSection: ShareViewController.targetsSection), 3)
        XCTAssertEqual(sheet.sendButton.configuration?.title, "Send")
        XCTAssertFalse(sheet.sendButton.isEnabled)
        window?.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        capture("share-gone")
    }

    func testTheOnlyChatGoneSaysSoNotNoConversations() async throws {
        let (sheet, source) = try await sheet(.ready([Self.targets[0]]))
        source.failing = ["Ana Morales": .conversationGone]
        sheet.tableView(sheet.table, didSelectRowAt: IndexPath(row: 0, section: ShareViewController.targetsSection))
        sheet.send()
        await sheet.sendTask?.value
        XCTAssertTrue(sheet.table.isHidden)
        XCTAssertFalse(sheet.status.isHidden || sheet.cancelButton.isHidden)
        window?.layoutIfNeeded()
        capture("share-only-chat-gone")
    }

    func testNoConversationsAndNothingToSendSayWhy() async throws {
        let (empty, _) = try await sheet(.ready([]))
        XCTAssertTrue(empty.table.isHidden && empty.sendButton.isHidden)
        XCTAssertFalse(empty.status.isHidden)
        capture("share-no-conversations")
        let (nothing, _) = try await sheet(.ready(Self.targets), input: .init(url: nil, text: nil))
        XCTAssertTrue(nothing.table.isHidden && nothing.sendButton.isHidden)
    }

    func testDarkAndLargeTextKeepTheHeaderReachable() async throws {
        let (dark, _) = try await sheet(.ready(Self.targets), style: .dark)
        dark.tableView(dark.table, didSelectRowAt: IndexPath(row: 1, section: ShareViewController.targetsSection))
        window?.layoutIfNeeded()
        capture("share-dark")
        let (large, _) = try await sheet(.ready(Self.targets), size: CGSize(width: 320, height: 568), category: .accessibilityExtraLarge)
        large.tableView(large.table, didSelectRowAt: IndexPath(row: 0, section: ShareViewController.targetsSection))
        window?.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(500))
        let bounds = large.view.bounds
        XCTAssertTrue(bounds.contains(large.sendButton.convert(large.sendButton.bounds, to: large.view)))
        XCTAssertTrue(bounds.contains(large.cancelButton.convert(large.cancelButton.bounds, to: large.view)))
        capture("share-se-ax3")
    }
}
