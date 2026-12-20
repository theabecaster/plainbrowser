import ImageIO
import Messages
import MessagesCore
import PlainShared
import UIKit
import UniformTypeIdentifiers
import XCTest

/// The highest of a value one thread samples until another stops it.
private final class Highest: @unchecked Sendable {
    private let lock = NSLock()
    private var running = true
    private var value: Int64

    init(_ start: Int64, sample: @escaping @Sendable () -> Int64) {
        value = start
        Thread { [self] in
            while lock.withLock({ running }) {
                let now = sample()
                lock.withLock { value = max(value, now) }
                usleep(500)
            }
        }.start()
    }

    func stop(_ last: Int64) -> Int64 {
        lock.withLock {
            running = false
            value = max(value, last)
            return value
        }
    }
}

/// The Share extension's sheet (docs/state-rules.md, "Messages: notifications and sharing"), laid
/// out in the host app: an extension cannot be loaded into a test. With
/// `/tmp/plain-msg-push-captures` present (a simulator run), each state is also written there as
/// a picture, for the design check.
@MainActor
final class ShareSheetTests: XCTestCase {
    private final class Source: ShareSource, @unchecked Sendable {
        var result: ShareSession.State
        var sent: [(HandoffRecord.Content, [ShareTarget])] = []
        /// Why a pick fails, by its title; a pick not named is sent.
        var failing: [String: ShareFailure] = [:]
        /// Picks that fail without a record (nil: every failed pick whose reason keeps one has it).
        var unkept: Set<String> = []
        /// What `sendLater` hands to Plain; nil: one per call.
        var hands: Int?
        init(_ result: ShareSession.State) { self.result = result }
        func state() -> ShareSession.State { result }
        /// Held while set: the send waits (the sheet shows "Sending") until `release()`.
        var holds = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        var later = 0
        var discarded = 0
        func release() {
            holds = false
            waiters.forEach { $0.resume() }
            waiters = []
        }
        func send(_ content: HandoffRecord.Content, to targets: [ShareTarget]) async -> ShareResult {
            // The test reads and sets this object on the main actor; so does the send.
            let failing = await MainActor.run { () -> [String: ShareFailure] in
                self.sent.append((content, targets))
                return self.failing
            }
            await withCheckedContinuation { waiter in
                Task { @MainActor in
                    if self.holds { self.waiters.append(waiter) } else { waiter.resume() }
                }
            }
            let unkept = await MainActor.run { self.unkept }
            let failed: [ShareResult.Failed] = targets.compactMap { t in failing[t.title].map { .init(target: t, reason: $0) } }
            return ShareResult(
                sent: targets.filter { failing[$0.title] == nil }, failed: failed,
                kept: Set(failed.filter { $0.reason.keepsRecord && !unkept.contains($0.target.title) }.map(\.target.id))
            )
        }
        func sendLater() -> Int {
            later += 1
            return hands ?? 1
        }
        func discardKept() { discarded += 1 }
        /// A made-up photo for any "photo-" name: a soft gradient, as a real face's JPEG.
        func avatar(named name: String) -> Data? {
            guard name.hasPrefix("photo-") else { return nil }
            let hue = CGFloat(abs(name.hashValue % 360)) / 360
            // At 1x: a friend's photo file is a 400 px JPEG; the test's own drawing is not the sheet's memory.
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            return UIGraphicsImageRenderer(size: CGSize(width: 400, height: 400), format: format).jpegData(withCompressionQuality: 0.8) { context in
                let colors = [UIColor(hue: hue, saturation: 0.45, brightness: 0.85, alpha: 1).cgColor,
                              UIColor(hue: hue + 0.1, saturation: 0.6, brightness: 0.5, alpha: 1).cgColor] as CFArray
                let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1])!
                context.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 400, y: 400), options: [])
                UIColor.white.withAlphaComponent(0.85).setFill()
                UIBezierPath(ovalIn: CGRect(x: 140, y: 90, width: 120, height: 120)).fill()
                UIBezierPath(ovalIn: CGRect(x: 80, y: 240, width: 240, height: 220)).fill()
            }
        }
    }

    /// Read Later and Add to Favorites' records, kept here.
    private final class Saves: ShareSaving, @unchecked Sendable {
        private let lock = NSLock()
        private var records: [ShareSave] = []
        private var failing: CocoaError.Code?
        var saved: [ShareSave] { lock.withLock { records } }
        /// The error the next saves throw; nil saves.
        var fails: CocoaError.Code? {
            get { lock.withLock { failing } }
            set { lock.withLock { failing = newValue } }
        }
        func save(_ save: ShareSave) throws {
            try lock.withLock {
                if let failing { throw CocoaError(failing) }
                records.append(save)
            }
        }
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
    /// The last sheet's saves.
    private var saves = Saves()

    override func tearDown() {
        window?.isHidden = true
        window = nil
    }

    /// The sheet in a window of its own, at a phone's size, loaded and laid out.
    /// `size`, `style`, `category`: nil keeps the screen's own (a matrix row's).
    private func sheet(
        _ state: ShareSession.State, input: HandoffRecord.Content = link, size: CGSize? = CGSize(width: 393, height: 640),
        style: UIUserInterfaceStyle? = .light, category: UIContentSizeCategory? = .large
    ) async throws -> (ShareViewController, Source) {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        // The host app opens with its search field focused: its keyboard would sit under the sheet.
        for window in scene.windows { window.endEditing(true) }
        let source = Source(state)
        let controller = ShareViewController()
        controller.source = source
        saves = Saves()
        controller.saves = saves
        controller.input = input
        controller.close = { _ in }
        // At rest at once: the card's rise and fall are the captures' and the strip's.
        controller.moves = false
        let window = UIWindow(windowScene: scene)
        window.frame = size.map { CGRect(origin: .zero, size: $0) } ?? scene.effectiveGeometry.coordinateSpace.bounds
        if let style { window.overrideUserInterfaceStyle = style }
        if let category { window.traitOverrides.preferredContentSizeCategory = category }
        window.rootViewController = controller
        window.windowLevel = .alert
        window.isHidden = false
        // A window sized like another phone overhangs the Duo's screen (466x678, 84 pt right inset) and picks up
        // its side insets; the sheet is right to follow them, so the test cancels them: it means a phone of that size.
        if size != nil {
            controller.additionalSafeAreaInsets = UIEdgeInsets(top: 0, left: -window.safeAreaInsets.left, bottom: 0, right: -window.safeAreaInsets.right)
        }
        self.window?.isHidden = true
        self.window = window
        await controller.loading?.value
        window.layoutIfNeeded()
        return (controller, source)
    }

    /// `live`: the screen as it is mid-animation (a frame strip), not after the next commit.
    private func capture(_ name: String, live: Bool = false) {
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
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: !live)
        }
        try? image.pngData()?.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
        // The matrix (scripts/matrix.sh) collects a run's attachments into its contact sheets.
        if ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1" {
            let attachment = XCTAttachment(image: image)
            attachment.name = "ext-" + name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    func testReadySendsOneRecordPerPickAndNamesTheOutcome() async throws {
        let (sheet, source) = try await sheet(.ready(Self.targets))
        XCTAssertFalse(sheet.grid.isHidden)
        XCTAssertEqual(sheet.grid.numberOfItems(inSection: ShareViewController.targetsSection), 4)
        XCTAssertTrue(sheet.status.isHidden)
        XCTAssertTrue(sheet.noteRow.isHidden, "the note and Send wait for a pick")
        XCTAssertFalse(sheet.savesRow.isHidden, "the foot keeps the link meanwhile")
        capture("share-ready")

        sheet.pick(0)
        XCTAssertFalse(sheet.noteRow.isHidden, "a pick brings the note and Send")
        XCTAssertTrue(sheet.savesRow.isHidden, "in the saves' place")
        XCTAssertEqual(sheet.sendButton.accessibilityLabel, "Send to Ana Morales")
        XCTAssertTrue(sheet.sendButton.isEnabled)
        sheet.pick(2)
        XCTAssertEqual(sheet.sendButton.accessibilityLabel, "Send separately to Ana Morales and Leo")
        window?.layoutIfNeeded()
        // Cancel stays in the header and Send on screen, whatever the title's length.
        let bounds = sheet.view.bounds
        let send = sheet.sendButton.convert(sheet.sendButton.bounds, to: sheet.view)
        XCTAssertTrue(bounds.contains(send) && !send.isEmpty, "Send at \(send) in \(bounds)")
        XCTAssertTrue(bounds.contains(sheet.cancelButton.convert(sheet.cancelButton.bounds, to: sheet.view)))
        // The picked faces' rings and checks finish springing in.
        sheet.note.text = "This one is for Saturday"
        try await Task.sleep(for: .milliseconds(600))
        window?.layoutIfNeeded()
        capture("share-picked")

        sheet.send()
        sheet.send() // a second tap while the first is being written sends nothing more
        await sheet.sendTask?.value
        XCTAssertEqual(source.sent.count, 1)
        var withNote = Self.link
        withNote.text = "This one is for Saturday"
        XCTAssertEqual(source.sent.first?.0, withNote, "the link, with the note")
        XCTAssertEqual(source.sent.first?.1.map(\.title), ["Ana Morales", "Leo"])
        // Sent: the plate says so, in place; nothing else replaces the sheet.
        XCTAssertEqual(sheet.sendButton.accessibilityLabel, "Sent")
        XCTAssertEqual(sheet.sendButton.configuration?.image, UIImage(systemName: ShareViewController.sentSymbol))
        XCTAssertFalse(sheet.sendButton.isUserInteractionEnabled)
        XCTAssertTrue(!sheet.cancelButton.isEnabled && sheet.status.isHidden && !sheet.grid.isHidden)
        try await Task.sleep(for: .milliseconds(350))
        window?.layoutIfNeeded()
        capture("share-sent")
    }

    /// While the send is on its way the button shows the wait and takes no second tap.
    func testSendShowsTheWaitThenTheCheckAndCloses() async throws {
        let (sheet, source) = try await sheet(.ready(Self.targets))
        var closed: Bool?
        sheet.close = { closed = $0 }
        source.holds = true
        sheet.pick(0)
        sheet.note.text = "This one is for Saturday"
        try await Task.sleep(for: .milliseconds(500))
        sheet.send()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(sheet.sendButton.accessibilityLabel, "Sending")
        XCTAssertEqual(sheet.sendButton.configuration?.showsActivityIndicator, true)
        XCTAssertFalse(sheet.sendButton.isUserInteractionEnabled)
        XCTAssertFalse(sheet.cancelButton.isEnabled)
        XCTAssertFalse(sheet.grid.allowsSelection)
        window?.layoutIfNeeded()
        capture("share-sending")
        source.release()
        await sheet.sendTask?.value
        XCTAssertEqual(sheet.sendButton.accessibilityLabel, "Sent")
        XCTAssertNil(closed, "the check is seen before the sheet goes")
        try await Task.sleep(for: .milliseconds(ShareChoices.sentHoldMs + 400))
        XCTAssertEqual(closed, true)
    }

    /// No connection: one line, Try Again and Send Later from Plain. Try Again sends the same
    /// pick; the sheet never closes on a send that did not go.
    func testOfflineOffersTryAgainAndSendLater() async throws {
        let (sheet, source) = try await sheet(.ready(Self.targets))
        var closed: Bool?
        sheet.close = { closed = $0 }
        source.failing = ["Ana Morales": .offline]
        sheet.pick(0)
        sheet.send()
        await sheet.sendTask?.value
        XCTAssertEqual(sheet.notice.label.text, "No connection. Not sent to Ana Morales.")
        XCTAssertEqual(sheet.retryButton.configuration?.title, "Try Again")
        XCTAssertFalse(sheet.retryButton.isHidden)
        XCTAssertTrue(sheet.sendButton.isHidden, "Try Again is the one way on")
        XCTAssertFalse(sheet.laterButton.isHidden)
        XCTAssertEqual(sheet.laterButton.configuration?.title, "Send Later from Plain")
        XCTAssertFalse(sheet.cancelButton.isHidden)
        XCTAssertFalse(sheet.grid.allowsSelection, "the picks are what the kept records hold")
        XCTAssertNil(closed)
        window?.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(500))
        capture("share-failed")

        source.failing = [:]
        sheet.retryButton.sendActions(for: .primaryActionTriggered)
        await sheet.sendTask?.value
        XCTAssertEqual(source.sent.count, 2)
        XCTAssertEqual(source.sent.last?.1.map(\.title), ["Ana Morales"])
        XCTAssertEqual(sheet.retryButton.accessibilityLabel, "Sent")
        XCTAssertTrue(sheet.notice.isHidden && (sheet.laterButton.isHidden || sheet.laterButton.alpha == 0))
    }

    func testSendLaterHandsItToPlainAndSaysSo() async throws {
        let (sheet, source) = try await sheet(.ready(Self.targets))
        source.failing = ["Ana Morales": .offline, "Leo": .offline]
        sheet.pick(0)
        sheet.pick(2)
        sheet.send()
        await sheet.sendTask?.value
        XCTAssertEqual(sheet.notice.label.text, "No connection. Not sent to Ana Morales and Leo.")
        sheet.laterButton.sendActions(for: .primaryActionTriggered)
        await sheet.sendTask?.value
        XCTAssertEqual(source.later, 1)
        XCTAssertEqual(sheet.status.text, "Saved. Open Plain to send it.")
        XCTAssertTrue(sheet.grid.isHidden && !sheet.cancelButton.isEnabled)
        window?.layoutIfNeeded()
        capture("share-send-later")
    }

    /// Bug audit D6: a send that failed before its record was written (the session file could
    /// not be read) has nothing for Plain. The sheet offers Try Again alone, never Send Later.
    func testAFailureWithNoRecordNeverOffersSendLater() async throws {
        let (sheet, source) = try await sheet(.ready(Self.targets))
        source.failing = ["Ana Morales": .needsPlain]
        source.unkept = ["Ana Morales"]
        sheet.pick(0)
        sheet.send()
        await sheet.sendTask?.value
        XCTAssertEqual(sheet.retryButton.configuration?.title, "Try Again")
        XCTAssertFalse(sheet.retryButton.isHidden)
        XCTAssertTrue(sheet.laterButton.isHidden, "nothing is kept to hand to Plain")
        sheet.retryButton.sendActions(for: .primaryActionTriggered)
        await sheet.sendTask?.value
        XCTAssertEqual(source.later, 0)
        XCTAssertEqual(source.sent.count, 2, "Try Again sends again")
    }

    /// Bug audit D6, Codex r1: one pick kept (no connection) and one with no record. Send Later
    /// would hand on only the first and say "Saved": it is not offered.
    func testSendLaterIsNotOfferedWhenAPickHasNoRecord() async throws {
        let (sheet, source) = try await sheet(.ready(Self.targets))
        source.failing = ["Ana Morales": .offline, "Leo": .needsPlain]
        source.unkept = ["Leo"]
        sheet.pick(0)
        sheet.pick(2)
        sheet.send()
        await sheet.sendTask?.value
        XCTAssertEqual(sheet.retryButton.configuration?.title, "Try Again")
        XCTAssertTrue(sheet.laterButton.isHidden)
    }

    /// Bug audit D6: Send Later that hands nothing to Plain never says "Saved"; Try Again stays.
    func testSendLaterThatHandsNothingNeverSaysSaved() async throws {
        let (sheet, source) = try await sheet(.ready(Self.targets))
        source.failing = ["Ana Morales": .offline]
        source.hands = 0
        sheet.pick(0)
        sheet.send()
        await sheet.sendTask?.value
        sheet.laterButton.sendActions(for: .primaryActionTriggered)
        await sheet.sendTask?.value
        XCTAssertEqual(source.later, 1)
        XCTAssertNotEqual(sheet.status.text, "Saved. Open Plain to send it.")
        XCTAssertFalse(sheet.grid.isHidden, "the sheet stays")
        XCTAssertFalse(sheet.retryButton.isHidden)
        XCTAssertEqual(sheet.retryButton.configuration?.title, "Try Again")
        XCTAssertTrue(sheet.laterButton.isHidden)
    }

    /// A request not accepted yet: another try cannot work, so the one button hands it to Plain.
    func testAPendingRequestOffersOnlySendLater() async throws {
        let (sheet, source) = try await sheet(.ready(Self.targets))
        source.failing = ["Leo": .waitingForAccept]
        sheet.pick(0)
        sheet.pick(2)
        sheet.send()
        await sheet.sendTask?.value
        XCTAssertEqual(sheet.notice.label.text, "Leo hasn't accepted your request yet.\nSent to Ana Morales.")
        XCTAssertEqual(sheet.retryButton.configuration?.title, "Send Later from Plain")
        XCTAssertTrue(sheet.laterButton.isHidden)
        window?.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(500))
        capture("share-failed-request")
        sheet.retryButton.sendActions(for: .primaryActionTriggered)
        await sheet.sendTask?.value
        XCTAssertEqual(source.later, 1)
        XCTAssertEqual(source.sent.count, 1, "nothing is sent again")
    }

    /// Cancel after a send that did not go drops what was kept: it never sends later.
    func testCancelAfterAFailedSendDropsIt() async throws {
        let (sheet, source) = try await sheet(.ready(Self.targets))
        var closed: Bool?
        sheet.close = { closed = $0 }
        source.failing = ["Ana Morales": .keyChanged]
        sheet.pick(0)
        sheet.send()
        await sheet.sendTask?.value
        XCTAssertEqual(sheet.notice.label.text, "Plain needs to check a new key before it sends to Ana Morales.")
        sheet.cancelButton.sendActions(for: .primaryActionTriggered)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(source.discarded, 1)
        XCTAssertEqual(source.later, 0)
        XCTAssertEqual(closed, false)
    }

    /// A long note never cuts the shared text's link (review M7): the note gives way, and the
    /// line under it says so.
    func testALongNoteIsShortenedAndTheLinkStaysWhole() async throws {
        let shared = "Read this: https://www.example.com/articles/the-long-way-home"
        let (sheet, source) = try await sheet(.ready(Self.targets), input: HandoffRecord.Content(url: nil, text: shared))
        XCTAssertTrue(sheet.noteLine.isHidden)
        sheet.pick(0)
        sheet.note.text = String(repeating: "word ", count: 1000)
        sheet.fitNote()
        XCTAssertFalse(sheet.noteLine.isHidden, "the cut is said")
        XCTAssertLessThanOrEqual((sheet.note.text ?? "").unicodeScalars.count, sheet.noteRoom)
        sheet.send()
        await sheet.sendTask?.value
        let text = try XCTUnwrap(source.sent.first?.0.text)
        XCTAssertTrue(text.hasSuffix(shared), "the shared text and its link are whole")
        XCTAssertLessThanOrEqual(text.unicodeScalars.count, MessagesRules.maxTextScalars)
    }

    /// Signed out: the link, Read Later and Add to Favorites, and why there is no one to send to.
    /// No search field, no faces, no Send.
    func testSignedOutOffersReadLaterAndFavorites() async throws {
        let (sheet, _) = try await sheet(.signedOut)
        assertSavesOnly(sheet, hint: ShareViewController.signedOutLine)
        XCTAssertEqual(sheet.readLaterButton.configuration?.title, "Read Later")
        XCTAssertEqual(sheet.favoriteButton.configuration?.title, "Add to Favorites")
        XCTAssertTrue(sheet.readLaterButton.isEnabled && sheet.favoriteButton.isEnabled)
        XCTAssertFalse(sheet.cancelButton.isHidden)
        // A short card: the link, the line, the two saves; most of the screen is the host app.
        XCTAssertLessThan(sheet.card.frame.height, sheet.view.bounds.height * 0.6)
        capture("share-signed-out")
    }

    /// Read Later writes one record with the page's address and title, says where it went, and
    /// closes on its own.
    func testReadLaterSavesTheLinkAndSaysWhere() async throws {
        let (sheet, _) = try await sheet(.signedOut)
        var closed: Bool?
        sheet.close = { closed = $0 }
        sheet.readLaterButton.sendActions(for: .primaryActionTriggered)
        sheet.favoriteButton.sendActions(for: .primaryActionTriggered) // a second tap while the first is written saves nothing more
        await sheet.sendTask?.value
        XCTAssertEqual(saves.saved.map(\.place), [.readingList])
        XCTAssertEqual(saves.saved.first?.url, Self.link.url)
        XCTAssertEqual(saves.saved.first?.title, "The long way home")
        // Said in place, on the button that did it; the card keeps its size.
        XCTAssertEqual(sheet.readLaterButton.configuration?.title, "Added to Reading List")
        XCTAssertTrue(sheet.readLaterButton.accessibilityTraits.contains(.selected))
        XCTAssertTrue(sheet.favoriteButton.isHidden, "the line takes the foot's width")
        XCTAssertTrue(sheet.status.isHidden && !sheet.grid.isHidden && !sheet.cancelButton.isEnabled)
        try await Task.sleep(for: .milliseconds(350))
        window?.layoutIfNeeded()
        capture("share-saved")
        XCTAssertNil(closed, "the line is seen before the sheet goes")
        try await Task.sleep(for: .milliseconds(ShareChoices.savedHoldMs))
        XCTAssertEqual(closed, true)
    }

    /// Signed in: the two sit under the link, above the faces. A pick turns them off (keeping the
    /// page closes the sheet, which would drop the pick); with nobody picked they work.
    func testSignedInOffersBothAboveTheFaces() async throws {
        let (sheet, _) = try await sheet(.ready(Self.targets))
        XCTAssertFalse(sheet.savesRow.isHidden)
        XCTAssertTrue(sheet.hint.isHidden, "there is someone to send to: nothing to explain")
        XCTAssertTrue(sheet.search.superview?.isHidden ?? false, "four friends: every face in sight, no search field")
        sheet.pick(0)
        XCTAssertTrue(sheet.savesRow.isHidden, "the note and Send take their place")
        XCTAssertFalse(sheet.readLaterButton.isEnabled || sheet.favoriteButton.isEnabled)
        sheet.favoriteButton.sendActions(for: .primaryActionTriggered)
        await sheet.sendTask?.value
        XCTAssertTrue(saves.saved.isEmpty)
        sheet.pick(0)
        XCTAssertTrue(sheet.readLaterButton.isEnabled && sheet.favoriteButton.isEnabled)
        XCTAssertFalse(sheet.savesRow.isHidden)
        sheet.favoriteButton.sendActions(for: .primaryActionTriggered)
        await sheet.sendTask?.value
        XCTAssertEqual(saves.saved.map(\.place), [.favorites])
        XCTAssertEqual(sheet.favoriteButton.configuration?.title, "Added to Favorites")
    }

    /// Shared text has nowhere to be kept: signed out, the line alone, and no dead buttons.
    func testSharedTextSignedOutSaysWhatSendingNeeds() async throws {
        let (sheet, _) = try await sheet(.signedOut, input: .init(url: nil, text: "Saturday, 10 am?"))
        XCTAssertTrue(sheet.grid.isHidden && sheet.noteRow.isHidden && sheet.savesRow.isHidden)
        XCTAssertEqual(sheet.status.text, ShareViewController.signedOutLine)
        XCTAssertNil(sheet.status.actionTitle)
    }

    func testAFailedSaveSaysSoAndOffersItAgain() async throws {
        let (sheet, _) = try await sheet(.signedOut)
        var closed: Bool?
        sheet.close = { closed = $0 }
        saves.fails = .fileWriteOutOfSpace
        sheet.readLaterButton.sendActions(for: .primaryActionTriggered)
        await sheet.sendTask?.value
        XCTAssertEqual(sheet.notice.label.text, "Couldn't save this. Free up space, then try again.")
        XCTAssertFalse(sheet.notice.isHidden || sheet.cancelButton.isHidden)
        XCTAssertTrue(sheet.readLaterButton.isEnabled && sheet.favoriteButton.isEnabled)
        XCTAssertNil(closed)
        window?.layoutIfNeeded()
        capture("share-save-failed")
        // Any other failure never blames space.
        saves.fails = .fileWriteUnknown
        sheet.favoriteButton.sendActions(for: .primaryActionTriggered)
        await sheet.sendTask?.value
        XCTAssertEqual(sheet.notice.label.text, "Couldn't save this. Try again.")
        XCTAssertNil(closed)
        saves.fails = nil
        sheet.readLaterButton.sendActions(for: .primaryActionTriggered)
        await sheet.sendTask?.value
        XCTAssertEqual(saves.saved.count, 1)
        XCTAssertEqual(sheet.readLaterButton.configuration?.title, "Added to Reading List")
    }

    /// The link and its two choices, with `hint` under them; nothing of the picker.
    private func assertSavesOnly(_ sheet: ShareViewController, hint: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(sheet.grid.isHidden, "the link and its choices", file: file, line: line)
        XCTAssertFalse(sheet.savesRow.isHidden, file: file, line: line)
        XCTAssertEqual(sheet.hint.isHidden ? nil : sheet.hint.label.text, hint, file: file, line: line)
        XCTAssertEqual(sheet.grid.numberOfItems(inSection: ShareViewController.targetsSection), 0, "no faces", file: file, line: line)
        XCTAssertTrue(sheet.search.superview?.isHidden ?? false, "no search field", file: file, line: line)
        XCTAssertTrue(sheet.noteRow.isHidden && sheet.retryButton.isHidden, "no note, no Send", file: file, line: line)
        XCTAssertTrue(sheet.status.isHidden, file: file, line: line)
    }

    func testASignOutDuringSendShowsSignedOut() async throws {
        let (sheet, source) = try await sheet(.ready(Self.targets))
        source.failing = ["Ana Morales": .signedOut]
        sheet.pick(0)
        sheet.send()
        await sheet.sendTask?.value
        assertSavesOnly(sheet, hint: ShareViewController.signedOutLine)
        XCTAssertTrue(sheet.notice.isHidden)
    }

    /// The server ended the session: nothing to send to, "sign in again"; the page can still be
    /// kept.
    func testASessionThatEndedSaysSignInAgainAndStillSaves() async throws {
        let (sheet, _) = try await sheet(.ended(.signInAgain))
        assertSavesOnly(sheet, hint: ShareViewController.signInAgain)
        capture("share-sign-in-again")
        sheet.readLaterButton.sendActions(for: .primaryActionTriggered)
        await sheet.sendTask?.value
        XCTAssertEqual(saves.saved.count, 1)
    }

    /// A banned account: one line about Messages; keeping the page is not Messages, so it works.
    func testABannedAccountSaysSoAndStillSaves() async throws {
        let (sheet, _) = try await sheet(.ended(.banned))
        assertSavesOnly(sheet, hint: ShareSession.bannedLine)
        XCTAssertFalse(sheet.cancelButton.isHidden)
        capture("share-banned")
        let (text, _) = try await self.sheet(.ended(.banned), input: .init(url: nil, text: "hi"))
        XCTAssertEqual(text.status.text, ShareSession.bannedLine)
        XCTAssertNil(text.status.actionTitle)
    }

    /// The server refuses the session during a send: the sheet shows the end it read again, once.
    func testASessionEndDuringSendShowsSignInAgain() async throws {
        let (sheet, source) = try await sheet(.ready(Self.targets))
        source.failing = ["Ana Morales": .signedOut]
        source.result = .ended(.signInAgain)
        sheet.pick(0)
        sheet.send()
        await sheet.sendTask?.value
        assertSavesOnly(sheet, hint: ShareViewController.signInAgain)
        XCTAssertTrue(sheet.notice.isHidden)
    }

    func testABanDuringSendShowsTheBan() async throws {
        let (sheet, source) = try await sheet(.ready(Self.targets))
        source.failing = ["Ana Morales": .banned]
        source.result = .ended(.banned)
        sheet.pick(0)
        sheet.send()
        await sheet.sendTask?.value
        assertSavesOnly(sheet, hint: ShareSession.bannedLine)
    }

    func testAPartialSendNamesTheFailedChatAndKeepsItPicked() async throws {
        let (sheet, source) = try await sheet(.ready(Self.targets))
        source.failing = ["Leo": .notSaved, "Trip to Lisbon": .conversationGone]
        for row in [0, 1, 2] {
            sheet.pick(row)
        }
        sheet.send()
        await sheet.sendTask?.value
        // The sheet stays: the gone chat leaves the list, the unsaved one stays picked for Send.
        XCTAssertFalse(sheet.notice.isHidden)
        XCTAssertEqual(sheet.notice.label.text, ShareTargets.outcome(ShareResult(
            sent: [Self.targets[0]],
            failed: [.init(target: Self.targets[1], reason: .conversationGone), .init(target: Self.targets[2], reason: .notSaved)]
        )))
        XCTAssertEqual(sheet.grid.numberOfItems(inSection: ShareViewController.targetsSection), 3)
        XCTAssertEqual(sheet.sendButton.accessibilityLabel, "Send to Leo")
        XCTAssertTrue(sheet.sendButton.isEnabled && !sheet.sendButton.isHidden && sheet.cancelButton.isEnabled)
        window?.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(500))
        capture("share-partial")

        // Send again: only the failed pick goes, and the sheet closes on its outcome.
        source.failing = [:]
        sheet.send()
        await sheet.sendTask?.value
        XCTAssertEqual(source.sent.last?.1.map(\.title), ["Leo"])
        XCTAssertTrue(sheet.notice.isHidden)
        XCTAssertEqual(sheet.sendButton.accessibilityLabel, "Sent")
    }

    func testAGoneChatWithTheRestSentClosesOnTheOutcome() async throws {
        let (sheet, source) = try await sheet(.ready(Self.targets))
        source.failing = ["Trip to Lisbon": .conversationGone]
        for row in [0, 1] {
            sheet.pick(row)
        }
        sheet.send()
        await sheet.sendTask?.value
        XCTAssertTrue(sheet.grid.isHidden && !sheet.cancelButton.isEnabled)
        XCTAssertFalse(sheet.status.isHidden)
        window?.layoutIfNeeded()
        capture("share-gone-rest-sent")
    }

    func testAGoneChatAloneKeepsTheSheetOpen() async throws {
        let (sheet, source) = try await sheet(.ready(Self.targets))
        source.failing = ["Ana Morales": .conversationGone]
        sheet.pick(0)
        sheet.send()
        await sheet.sendTask?.value
        XCTAssertFalse(sheet.notice.isHidden)
        XCTAssertEqual(sheet.grid.numberOfItems(inSection: ShareViewController.targetsSection), 3)
        XCTAssertTrue(sheet.noteRow.isHidden, "nobody picked: no note, no Send")
        XCTAssertFalse(sheet.savesRow.isHidden, "the link's two choices are back")
        window?.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        capture("share-gone")
    }

    func testTheOnlyChatGoneSaysSoNotNoConversations() async throws {
        let (sheet, source) = try await sheet(.ready([Self.targets[0]]))
        source.failing = ["Ana Morales": .conversationGone]
        sheet.pick(0)
        sheet.send()
        await sheet.sendTask?.value
        // The line above the link says it; the page can still be kept.
        XCTAssertFalse(sheet.notice.isHidden || sheet.cancelButton.isHidden)
        XCTAssertTrue(sheet.hint.isHidden, "one line about it, not two")
        XCTAssertFalse(sheet.savesRow.isHidden)
        XCTAssertEqual(sheet.grid.numberOfItems(inSection: ShareViewController.targetsSection), 0)
        window?.layoutIfNeeded()
        capture("share-only-chat-gone")
        // Shared text: the failure is the whole story.
        let (text, textSource) = try await self.sheet(.ready([Self.targets[0]]), input: .init(url: nil, text: "hi"))
        textSource.failing = ["Ana Morales": .conversationGone]
        text.pick(0)
        text.send()
        await text.sendTask?.value
        XCTAssertTrue(text.grid.isHidden)
        XCTAssertFalse(text.status.isHidden || text.cancelButton.isHidden)
    }

    func testNoConversationsAndNothingToSendSayWhy() async throws {
        let (empty, _) = try await sheet(.ready([]))
        // Never "No conversations yet" to someone who may have friends (TestFlight 2612070846):
        // the list comes from Plain, so the line says to open it.
        assertSavesOnly(empty, hint: ShareViewController.noOneYet)
        capture("share-no-conversations")
        let (text, _) = try await sheet(.ready([]), input: .init(url: nil, text: "hi"))
        XCTAssertTrue(text.grid.isHidden && text.noteRow.isHidden)
        XCTAssertEqual(text.status.text, ShareViewController.noOneYet)
        let (nothing, _) = try await sheet(.ready(Self.targets), input: .init(url: nil, text: nil))
        XCTAssertTrue(nothing.grid.isHidden && nothing.noteRow.isHidden)
    }

    func testDarkAndLargeTextKeepTheHeaderReachable() async throws {
        let (dark, _) = try await sheet(.ready(Self.targets), style: .dark)
        dark.pick(1)
        window?.layoutIfNeeded()
        capture("share-dark")
        let (large, _) = try await sheet(.ready(Self.targets), size: CGSize(width: 320, height: 568), category: .accessibilityExtraLarge)
        large.pick(0)
        window?.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(500))
        let bounds = large.view.bounds
        let send = large.sendButton.convert(large.sendButton.bounds, to: large.view)
        XCTAssertTrue(bounds.contains(send) && !send.isEmpty, "Send at \(send) in \(bounds)")
        XCTAssertTrue(bounds.contains(large.cancelButton.convert(large.cancelButton.bounds, to: large.view)))
        // The picked face is in sight, clear of the card's foot.
        let face = try XCTUnwrap(large.grid.layoutAttributesForItem(at: IndexPath(item: 0, section: ShareViewController.targetsSection)))
        let faceBottom = large.grid.convert(face.frame, to: large.view).maxY
        XCTAssertLessThanOrEqual(faceBottom, large.composer.convert(large.composer.bounds, to: large.view).minY + 1)
        capture("share-se-ax3")
    }

    // MARK: The grid (owner feedback, 2026-12-07)

    /// Many friends, with photos for some and groups drawn as two faces.
    private static let crowd: [ShareTarget] = {
        let names = [
            "Ana Morales", "Leo", "Mamá", "Lucía Fernández", "Tomás Okonkwo-Bright", "Hana Sato", "Omar Haddad", "Grace Liu",
            "Pedro Alvarez", "Zoe Martin", "Kofi Mensah", "Inês Duarte", "Max Weber", "Priya Raman", "Alexandria Montgomery", "Bea",
        ]
        var all = names.enumerated().map { index, name in
            ShareTarget(
                id: id(UInt8(10 + index)), title: name, detail: "@" + name.lowercased().prefix(4), avatar: nil, isGroup: false,
                faces: [ShareFace(account: id(UInt8(100 + index)), name: name, avatar: index % 3 == 1 ? "photo-\(index % 4)" : nil)]
            )
        }
        all.insert(ShareTarget(
            id: id(60), title: "Trip to Lisbon", detail: "4 people", avatar: nil, isGroup: true,
            faces: [ShareFace(account: id(100), name: "Ana", avatar: nil), ShareFace(account: id(103), name: "Lucía", avatar: "photo-1")],
            haystack: "trip to lisbon ana morales lucía fernández ana lucia"
        ), at: 2)
        all.insert(ShareTarget(
            id: id(61), title: "Saturday football", detail: "6 people", avatar: nil, isGroup: true,
            faces: [ShareFace(account: id(104), name: "Tomás", avatar: nil), ShareFace(account: id(106), name: "Omar", avatar: nil)]
        ), at: 6)
        return all
    }()

    /// The columns of the grid's first row.
    private func columns(_ sheet: ShareViewController) -> Int {
        sheet.grid.layoutIfNeeded()
        let section = ShareViewController.targetsSection
        let frames = (0..<sheet.grid.numberOfItems(inSection: section)).compactMap {
            sheet.grid.layoutAttributesForItem(at: IndexPath(item: $0, section: section))?.frame
        }
        guard let first = frames.first else { return 0 }
        let row = frames.filter { abs($0.minY - first.minY) < 1 }
        // Every face of the row is on screen, none past the grid's edge.
        XCTAssertTrue(row.allSatisfy { $0.maxX <= sheet.grid.bounds.width + 0.5 }, "a row fits the grid's width")
        return row.count
    }

    func testTheGridHasFourColumnsOnAPhoneTwoAtAccessibilitySizesMoreWhenWide() async throws {
        let (phone, _) = try await sheet(.ready(Self.crowd))
        XCTAssertEqual(columns(phone), 4)
        let (se, _) = try await sheet(.ready(Self.crowd), size: CGSize(width: 375, height: 667))
        XCTAssertEqual(columns(se), 4)
        let (widest, _) = try await sheet(.ready(Self.crowd), size: CGSize(width: 440, height: 956))
        XCTAssertEqual(columns(widest), 4, "the Pro Max: four, the names whole")
        let (large, _) = try await sheet(.ready(Self.crowd), category: .accessibilityExtraExtraExtraLarge)
        XCTAssertEqual(columns(large), 2)
        let (wide, _) = try await sheet(.ready(Self.crowd), size: CGSize(width: 700, height: 668))
        XCTAssertGreaterThanOrEqual(columns(wide), 5, "more than a phone; side safe areas (the Duo open) take a little width")
    }

    func testSearchFiltersLiveAndKeepsEveryPick() async throws {
        let (sheet, source) = try await sheet(.ready(Self.crowd))
        XCTAssertFalse(sheet.search.superview?.isHidden ?? true, "past three rows of faces: the search field")
        sheet.pick(0) // Ana Morales
        sheet.searchBar(sheet.search, textDidChange: "@hana")
        XCTAssertEqual(sheet.grid.numberOfItems(inSection: ShareViewController.targetsSection), 1, "Hana, by her username")
        XCTAssertEqual(sheet.sendButton.accessibilityLabel, "Send to Ana Morales", "a pick the search hides still counts")
        sheet.pick(0) // Hana Sato
        XCTAssertEqual(sheet.sendButton.accessibilityLabel, "Send separately to Ana Morales and Hana Sato")
        XCTAssertEqual(sheet.pickCount.isHidden ? nil : sheet.pickCount.text?.trimmingCharacters(in: .whitespaces), "2", "a pick the search hides still counts, on the plate")
        sheet.searchBar(sheet.search, textDidChange: "lucia")
        XCTAssertEqual(sheet.grid.numberOfItems(inSection: ShareViewController.targetsSection), 2, "Lucía, and the group she is in, without the accent")
        sheet.searchBar(sheet.search, textDidChange: "zzz")
        XCTAssertEqual(sheet.grid.numberOfItems(inSection: ShareViewController.targetsSection), 0)
        XCTAssertFalse(sheet.noMatch.isHidden)
        XCTAssertEqual(sheet.noMatch.text, "No one matches “zzz”.")
        window?.layoutIfNeeded()
        capture("share-search-none")
        sheet.searchBar(sheet.search, textDidChange: "")
        XCTAssertTrue(sheet.noMatch.isHidden)
        XCTAssertEqual(sheet.grid.numberOfItems(inSection: ShareViewController.targetsSection), Self.crowd.count)
        sheet.send()
        await sheet.sendTask?.value
        XCTAssertEqual(source.sent.first?.1.map(\.title), ["Ana Morales", "Hana Sato"], "picks in the order they were made")
    }

    // MARK: The card (share-sheet-design, owner, 2026-12-09)

    /// A few friends make a short card over the host app; a crowd takes the room there is and
    /// scrolls, under the status bar's strip of the app.
    func testTheCardIsAsTallAsItsContent() async throws {
        let (few, _) = try await sheet(.ready(Self.targets), size: CGSize(width: 402, height: 874))
        let fewHeight = few.card.frame.height
        XCTAssertLessThan(fewHeight, 874 * 0.55, "one row of faces: a short card")
        XCTAssertEqual(few.card.frame.maxY, few.view.bounds.maxY, accuracy: 0.5, "on the screen's foot")
        let (crowd, _) = try await sheet(.ready(Self.crowdWithGroupPhoto), size: CGSize(width: 402, height: 874))
        XCTAssertGreaterThan(crowd.card.frame.height, fewHeight)
        XCTAssertGreaterThanOrEqual(crowd.card.frame.minY, crowd.view.safeAreaInsets.top + ShareChoices.cardTopGap - 0.5)
        let (signedOut, _) = try await sheet(.signedOut, size: CGSize(width: 402, height: 874))
        XCTAssertLessThan(signedOut.card.frame.height, fewHeight, "no faces: shorter still")
    }

    /// A pick puts the note and Send where Read Later and Add to Favorites were: the card keeps
    /// its height and the faces stay where they are.
    func testAPickSwapsTheSavesForTheNoteInPlace() async throws {
        let (sheet, _) = try await sheet(.ready(Self.targets), size: CGSize(width: 402, height: 874))
        let before = sheet.card.frame
        let face = try XCTUnwrap(sheet.grid.layoutAttributesForItem(at: IndexPath(item: 0, section: ShareViewController.targetsSection))).frame
        sheet.pick(0)
        window?.layoutIfNeeded()
        XCTAssertFalse(sheet.noteRow.isHidden)
        XCTAssertTrue(sheet.savesRow.isHidden)
        XCTAssertEqual(sheet.card.frame.minY, before.minY, accuracy: 1, "the card does not jump")
        let after = try XCTUnwrap(sheet.grid.layoutAttributesForItem(at: IndexPath(item: 0, section: ShareViewController.targetsSection))).frame
        XCTAssertEqual(after.minY, face.minY, accuracy: 0.5)
        // Send sits inside the note's field, at least a finger's width to touch.
        XCTAssertTrue(sheet.noteRow.bounds.contains(sheet.sendButton.convert(sheet.sendButton.bounds, to: sheet.noteRow)))
        let center = CGPoint(x: sheet.sendButton.bounds.midX, y: sheet.sendButton.bounds.midY)
        XCTAssertTrue(sheet.sendButton.point(inside: center.applying(.init(translationX: 21, y: 0)), with: nil), "44 pt to touch")
    }

    /// A tap above the card and a swipe down are Cancel; while a send is on its way neither is.
    func testATapAboveTheCardCancels() async throws {
        let (sheet, source) = try await sheet(.ready(Self.targets))
        var closed: Bool?
        sheet.close = { closed = $0 }
        source.holds = true
        sheet.pick(0)
        sheet.send()
        try await Task.sleep(for: .milliseconds(200))
        sheet.dim.sendActions(for: .touchUpInside)
        XCTAssertNil(closed, "a send on its way is never dropped by a tap outside")
        source.release()
        await sheet.sendTask?.value
        let (other, _) = try await self.sheet(.ready(Self.targets))
        var otherClosed: Bool?
        other.close = { otherClosed = $0 }
        other.dim.sendActions(for: .touchUpInside)
        XCTAssertEqual(otherClosed, false)
    }

    /// The pick count shows from two picks on, and never without Send beside it.
    func testThePickCountGoesWithSend() async throws {
        let (sheet, source) = try await sheet(.ready(Self.targets))
        sheet.pick(0)
        XCTAssertTrue(sheet.pickCount.isHidden, "one pick: the face says it")
        sheet.pick(2)
        XCTAssertFalse(sheet.pickCount.isHidden)
        source.failing = ["Ana Morales": .offline, "Leo": .offline]
        sheet.note.text = "Saturday?"
        sheet.send()
        await sheet.sendTask?.value
        XCTAssertTrue(sheet.sendButton.isHidden && sheet.pickCount.isHidden, "Try Again's state: no Send, no count")
    }

    /// Cancel twice (VoiceOver's escape, a tap outside while the card goes down) ends the
    /// extension once, after the card has gone; a send's kept records are dropped once.
    func testTheCardClosesOnce() async throws {
        let (sheet, source) = try await sheet(.ready(Self.targets))
        var closes: [Bool] = []
        sheet.close = { closes.append($0) }
        source.failing = ["Ana Morales": .offline]
        sheet.pick(0)
        sheet.send()
        await sheet.sendTask?.value
        sheet.moves = true
        XCTAssertTrue(sheet.accessibilityPerformEscape())
        XCTAssertFalse(sheet.accessibilityPerformEscape(), "already closing")
        sheet.dim.sendActions(for: .touchUpInside)
        await sheet.sendTask?.value
        // The close comes at the end of the card's move: wait for it, bounded (a fixed 800 ms
        // ran out on a loaded test Mac, ci-green-3, 2026-12-17).
        let deadline = ContinuousClock.now + .seconds(30)
        while closes.isEmpty, ContinuousClock.now < deadline {
            // A poll's interval, inside a bounded wait that ends as soon as the card closed.
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(closes, [false], "the card did not close")
        // A second close would come from the second ask's own move: a short wait for nothing
        // (a slow Mac only lets it pass).
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertEqual(closes, [false])
        XCTAssertEqual(source.discarded, 1)
    }

    /// Try Again that goes: its own place shows the check, with or without a note; nothing still
    /// spins and the card keeps its height.
    func testATryAgainThatGoesShowsTheCheckInPlace() async throws {
        for typed in ["", "Saturday?"] {
            let (sheet, source) = try await sheet(.ready(Self.targets))
            source.failing = ["Ana Morales": .offline]
            sheet.pick(0)
            sheet.note.text = typed
            sheet.send()
            await sheet.sendTask?.value
            XCTAssertFalse(sheet.retryButton.isHidden)
            source.failing = [:]
            window?.layoutIfNeeded()
            let height = sheet.card.frame.height
            sheet.retryButton.sendActions(for: .primaryActionTriggered)
            await sheet.sendTask?.value
            window?.layoutIfNeeded()
            XCTAssertEqual(sheet.card.frame.height, height, accuracy: 0.5, typed)
            XCTAssertFalse(sheet.retryButton.isHidden, typed)
            XCTAssertEqual(sheet.retryButton.configuration?.showsActivityIndicator, false, typed)
            XCTAssertEqual(sheet.retryButton.configuration?.image, UIImage(systemName: ShareViewController.sentSymbol), typed)
            XCTAssertEqual(sheet.retryButton.accessibilityLabel, "Sent", typed)
        }
    }

    /// A send that did not go at an accessibility size on an SE: Try Again and Send Later from
    /// Plain are on screen, under the card's body, never pushed off its foot.
    func testTryAgainIsOnScreenAtLargeText() async throws {
        let (sheet, source) = try await sheet(
            .ready(Self.crowd), size: CGSize(width: 375, height: 667), category: .accessibilityExtraLarge
        )
        source.failing = ["Ana Morales": .offline]
        sheet.pick(0)
        sheet.send()
        await sheet.sendTask?.value
        window?.layoutIfNeeded()
        let bounds = sheet.view.bounds
        for button in [sheet.retryButton, sheet.laterButton, sheet.cancelButton] {
            let frame = button.convert(button.bounds, to: sheet.view)
            // Whole: never squeezed by the body (an SE at AX3 once had Try Again 0 pt tall).
            if button !== sheet.cancelButton { XCTAssertGreaterThanOrEqual(frame.height, 43.5, button.accessibilityIdentifier ?? "") }
            XCTAssertTrue(bounds.contains(frame) && !frame.isEmpty, "\(button.accessibilityIdentifier ?? "") at \(frame), card \(sheet.card.frame), grid \(sheet.grid.frame), foot \(sheet.composer.frame)")
        }
        XCTAssertGreaterThanOrEqual(sheet.card.frame.minY, 0)
    }

    /// The search field shows only past three rows of faces, and then stays while it has a query.
    func testSearchShowsPastThreeRows() async throws {
        let (few, _) = try await sheet(.ready(Self.targets))
        XCTAssertTrue(few.search.superview?.isHidden ?? false)
        let twelve = Array(Self.crowd.prefix(12))
        let (full, _) = try await sheet(.ready(twelve))
        XCTAssertTrue(full.search.superview?.isHidden ?? false, "three rows of four: all in sight")
        let (more, _) = try await sheet(.ready(Array(Self.crowd.prefix(13))))
        XCTAssertFalse(more.search.superview?.isHidden ?? true)
    }

    func testAFaceSaysItsNameAndWhetherItIsPicked() async throws {
        let (sheet, _) = try await sheet(.ready(Self.targets))
        let path = IndexPath(item: 0, section: ShareViewController.targetsSection)
        var cell = try XCTUnwrap(sheet.grid.cellForItem(at: path) as? TargetCell)
        XCTAssertEqual(cell.accessibilityLabel, "Ana Morales")
        XCTAssertEqual(cell.accessibilityValue, "@ana")
        XCTAssertFalse(cell.accessibilityTraits.contains(.selected))
        sheet.pick(0)
        cell = try XCTUnwrap(sheet.grid.cellForItem(at: path) as? TargetCell)
        XCTAssertTrue(cell.accessibilityTraits.contains(.selected) && cell.accessibilityTraits.contains(.button))
        sheet.pick(0)
        XCTAssertFalse(cell.accessibilityTraits.contains(.selected), "a second tap unpicks")
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertTrue(sheet.noteRow.isHidden, "nobody picked: the note and Send go")
    }

    /// The extension's memory: a crowd of faces with photos, scrolled end to end, stays far
    /// inside the 60 MB budget (messages-placement.md §4).
    func testACrowdOfPhotosStaysLight() async throws {
        let many = (0..<300).map { index in
            ShareTarget(
                id: Self.id16(index), title: "Friend \(index)", detail: "@f\(index)", avatar: nil, isGroup: false,
                faces: [ShareFace(account: Self.id16(1000 + index), name: "Friend", avatar: "photo-\(index)")]
            )
        }
        // The first screen pays the process's one-time costs (frameworks, fonts, the paper);
        // what the faces cost is what scrolling through all of them adds on top.
        let (sheet, _) = try await sheet(.ready(many))
        try await Task.sleep(for: .milliseconds(800))
        let before = Self.footprint()
        for _ in 0..<12 {
            sheet.grid.contentOffset.y += sheet.grid.bounds.height
            sheet.grid.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(150))
        }
        let grown = Double(Self.footprint() - before) / 1_048_576
        print("share grid: footprint grew \(String(format: "%.1f", grown)) MB over 300 faces with photos, to \(Self.footprint() / 1_048_576) MB")
        XCTAssertLessThan(grown, 24, "300 faces cost at most the face cache and a screen of cells")
    }

    /// The extension's picture decodes (a page's picture, a shared photo) on whatever runs the
    /// test, the device included: ImageIO's thumbnail, never the whole picture. Each format's
    /// worst moment is printed; a GIF past the extension's cap is refused from its header.
    func testLargePicturesDecodeLight() async throws {
        let cap = CardBuilder.shareExtensionWholeDecodePixels
        let cases: [(String, Int, Int, UTType)] = [
            ("jpeg 8000x6000", 8000, 6000, .jpeg), ("png 4000x3000", 4000, 3000, .png), ("heic 8000x6000", 8000, 6000, .heic),
            ("gif 2048x2048", 2048, 2048, .gif), ("gif 7000x7000", 7000, 7000, .gif),
        ]
        for (name, width, height, type) in cases {
            let data = try XCTUnwrap(autoreleasepool { Self.noisyPicture(width: width, height: height, type: type) })
            try await Task.sleep(for: .milliseconds(300))
            let base = Self.footprint()
            let highest = Highest(base) { Self.footprint() }
            let made = autoreleasepool { CardBuilder.thumbnail(data, wholeDecodePixels: cap) != nil }
            let grown = Double(highest.stop(Self.footprint()) - base) / 1_048_576
            print("share memory: decode \(name), \(data.count / 1024) KB: peak +\(String(format: "%.1f", grown)) MB, \(made ? "made" : "refused")")
            XCTAssertEqual(made, name != "gif 7000x7000", name)
            XCTAssertLessThan(grown, 60, name)
        }
    }

    /// A photo-like picture: a gradient with blocks over it, so it compresses as a photo does.
    nonisolated private static func noisyPicture(width: Int, height: Int, type: UTType) -> Data? {
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ), let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: [UIColor.systemOrange.cgColor, UIColor.systemBlue.cgColor] as CFArray, locations: [0, 1]
        ) else { return nil }
        context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: width, y: height), options: [])
        for i in 0..<4000 {
            context.setFillColor(CGColor(red: Double(i % 7) / 7, green: 0.5, blue: Double(i % 3) / 3, alpha: 1))
            context.fill(CGRect(x: (i * 7919) % width, y: (i * 104_729) % height, width: 37, height: 23))
        }
        guard let image = context.makeImage() else { return nil }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? out as Data : nil
    }

    private static func id16(_ n: Int) -> ID16 {
        var bytes = Data(repeating: 0, count: 16)
        bytes[14] = UInt8(n >> 8 & 0xFF)
        bytes[15] = UInt8(n & 0xFF)
        return ID16(bytes)!
    }

    nonisolated private static func footprint() -> Int64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Int64(info.phys_footprint) : 0
    }

    /// The grid on every screen the owner checks: many friends, a pick with a note, a search, in
    /// light and dark, on an SE, an iPhone 17, the Duo's inner screen and at the largest text.
    func testCaptureTheGrid() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let screens: [(String, CGSize, UIUserInterfaceStyle, UIContentSizeCategory, Bool)] = [
            ("17", CGSize(width: 402, height: 874), .light, .large, false),
            ("17-dark", CGSize(width: 402, height: 874), .dark, .large, false),
            ("se", CGSize(width: 375, height: 667), .light, .large, false),
            ("se-dark", CGSize(width: 375, height: 667), .dark, .large, false),
            ("duo-inner", CGSize(width: 620, height: 668), .light, .large, true),
            ("duo-inner-dark", CGSize(width: 620, height: 668), .dark, .large, true),
            ("17-ax5", CGSize(width: 402, height: 874), .light, .accessibilityExtraExtraExtraLarge, false),
            ("se-ax5-dark", CGSize(width: 375, height: 667), .dark, .accessibilityExtraExtraExtraLarge, false),
        ]
        // Frame strips at 30 fps of a pick (the ring and check springing in, the composer rising)
        // and of Send (the outcome replacing the sheet), for the motion review.
        let (motion, _) = try await sheet(.ready(Self.crowd), size: CGSize(width: 402, height: 874))
        try await Task.sleep(for: .milliseconds(400))
        motion.pick(1)
        for frame in 0..<15 {
            capture(String(format: "frames-pick-%02d", frame), live: true)
            try await Task.sleep(for: .milliseconds(33))
        }
        motion.note.text = "Saturday, 10 am?"
        motion.send()
        for frame in 0..<15 {
            capture(String(format: "frames-send-%02d", frame), live: true)
            try await Task.sleep(for: .milliseconds(33))
        }
        await motion.sendTask?.value
        for (name, size, style, category, regular) in screens {
            let (grid, _) = try await sheet(.ready(Self.crowd), size: size, style: style, category: category)
            if regular { window?.traitOverrides.horizontalSizeClass = .regular }
            try await Task.sleep(for: .milliseconds(400))
            window?.layoutIfNeeded()
            capture("grid-\(name)-many")
            grid.pick(0)
            grid.pick(2)
            grid.pick(4)
            grid.note.text = "Saturday, 10 am?"
            try await Task.sleep(for: .milliseconds(600))
            window?.layoutIfNeeded()
            capture("grid-\(name)-picked-note")
            grid.searchBar(grid.search, textDidChange: "an")
            grid.search.text = "an"
            try await Task.sleep(for: .milliseconds(300))
            window?.layoutIfNeeded()
            capture("grid-\(name)-search")
            _ = try await sheet(.ready([]), size: size, style: style, category: category)
            window?.layoutIfNeeded()
            capture("grid-\(name)-empty")
        }
    }

    /// Read Later and Add to Favorites on the matrix's rows (scripts/matrix.sh
    /// `-only-testing:PlainTests/ShareSheetTests/testCaptureSaves`): the sheet at the screen's own
    /// size, text size and appearance, signed in, signed out, and the saved line.
    func testCaptureSaves() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let (signedIn, _) = try await sheet(.ready(Self.crowd), size: nil, style: nil, category: nil)
        try await Task.sleep(for: .milliseconds(400))
        window?.layoutIfNeeded()
        capture("saves-signed-in")
        signedIn.pick(0)
        try await Task.sleep(for: .milliseconds(600))
        window?.layoutIfNeeded()
        capture("saves-signed-in-picked")
        _ = try await sheet(.signedOut, size: nil, style: nil, category: nil)
        try await Task.sleep(for: .milliseconds(300))
        window?.layoutIfNeeded()
        capture("saves-signed-out")
        _ = try await sheet(.ended(.signInAgain), size: nil, style: nil, category: nil)
        window?.layoutIfNeeded()
        capture("saves-sign-in-again")
        let (saving, _) = try await sheet(.signedOut, size: nil, style: nil, category: nil)
        saving.readLaterButton.sendActions(for: .primaryActionTriggered)
        await saving.sendTask?.value
        try await Task.sleep(for: .milliseconds(450))
        window?.layoutIfNeeded()
        capture("saves-saved")
        let (failing, _) = try await sheet(.signedOut, size: nil, style: nil, category: nil)
        saves.fails = .fileWriteOutOfSpace
        failing.readLaterButton.sendActions(for: .primaryActionTriggered)
        await failing.sendTask?.value
        try await Task.sleep(for: .milliseconds(300))
        window?.layoutIfNeeded()
        capture("saves-failed")
    }

    // MARK: Captures of every state (share-sheet-design, owner, 2026-12-09)

    /// The crowd with a group that has a photo of its own (group photos, 2026-12-09).
    private static let crowdWithGroupPhoto: [ShareTarget] = {
        var all = crowd
        all.insert(ShareTarget(
            id: id(62), title: "Climbing crew", detail: "5 people", avatar: "photo-group", isGroup: true,
            faces: [ShareFace(account: id(105), name: "Hana", avatar: nil), ShareFace(account: id(107), name: "Grace", avatar: nil)]
        ), at: 1)
        return all
    }()

    /// Every state of the sheet on the matrix's rows (scripts/matrix.sh
    /// `-only-testing:PlainTests/ShareSheetTests/testCaptureStates`): at the screen's own size,
    /// text size and appearance. Written against what the sheet had before and after the
    /// redesign, so one test captures both.
    func testCaptureStates() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        func open(
            _ state: ShareSession.State, input: HandoffRecord.Content = Self.link
        ) async throws -> (ShareViewController, Source) {
            let made = try await sheet(state, input: input, size: nil, style: nil, category: nil)
            try await Task.sleep(for: .milliseconds(400))
            window?.layoutIfNeeded()
            return made
        }
        func settle(_ ms: Int = 600) async throws {
            try await Task.sleep(for: .milliseconds(ms))
            window?.layoutIfNeeded()
        }

        _ = try await open(.ready(Self.targets))
        capture("state-few")
        let (many, _) = try await open(.ready(Self.crowdWithGroupPhoto))
        capture("state-many")
        many.pick(0)
        try await settle()
        capture("state-picked-one")
        many.pick(2)
        many.pick(5)
        many.note.text = "Saturday, 10 am?"
        try await settle()
        capture("state-picked-several")
        many.note.becomeFirstResponder()
        try await settle(900)
        capture("state-note-keyboard")
        many.view.endEditing(true)
        try await settle(500)
        many.searchBar(many.search, textDidChange: "an")
        many.search.text = "an"
        try await settle(300)
        capture("state-search")

        let (sending, sendingSource) = try await open(.ready(Self.targets))
        sendingSource.holds = true
        sending.pick(0)
        try await settle(500)
        sending.send()
        try await settle(300)
        capture("state-sending")
        sendingSource.release()
        await sending.sendTask?.value
        try await settle(350)
        capture("state-sent")

        let (failed, failedSource) = try await open(.ready(Self.targets))
        failedSource.failing = ["Ana Morales": .offline]
        failed.pick(0)
        failed.send()
        await failed.sendTask?.value
        try await settle(500)
        capture("state-failed-offline")

        let (saving, _) = try await open(.ready(Self.targets))
        saving.readLaterButton.sendActions(for: .primaryActionTriggered)
        await saving.sendTask?.value
        try await settle(450)
        capture("state-saved-reading-list")
        let (favoring, _) = try await open(.signedOut)
        favoring.favoriteButton.sendActions(for: .primaryActionTriggered)
        await favoring.sendTask?.value
        try await settle(450)
        capture("state-saved-favorites")
        let (saveFailing, _) = try await open(.signedOut)
        saves.fails = .fileWriteOutOfSpace
        saveFailing.readLaterButton.sendActions(for: .primaryActionTriggered)
        await saveFailing.sendTask?.value
        try await settle(300)
        capture("state-save-failed")

        _ = try await open(.signedOut)
        capture("state-signed-out")
        _ = try await open(.ended(.signInAgain))
        capture("state-sign-in-again")
        _ = try await open(.ready([]))
        capture("state-nobody-listed")
        _ = try await open(.signedOut, input: .init(url: nil, text: "Saturday, 10 am? Bring the blue tent."))
        capture("state-signed-out-text")

        let long = HandoffRecord.Content(
            url: URL(string: "https://www.example.com/articles/the-long-way-home"),
            title: "The long way home: a walk across the Pyrenees in eleven days, with a tent, two maps and no plan at all",
            text: nil
        )
        _ = try await open(.ready(Self.targets), input: long)
        capture("state-long-title")
        _ = try await open(.ready(Self.targets), input: .init(url: URL(string: "https://www.example.com/articles/the-long-way-home"), text: nil))
        capture("state-no-title")
        let (text, _) = try await open(.ready(Self.targets), input: .init(url: nil, text: "Saturday, 10 am? Bring the blue tent."))
        text.pick(1)
        try await settle()
        capture("state-text-only")

        let (rtl, _) = try await open(.ready(Self.crowdWithGroupPhoto))
        window?.traitOverrides.layoutDirection = .rightToLeft
        rtl.view.semanticContentAttribute = .forceRightToLeft
        for view in Self.descendants(of: rtl.view) { view.semanticContentAttribute = .forceRightToLeft }
        rtl.grid.collectionViewLayout.invalidateLayout()
        rtl.pick(0)
        try await settle()
        capture("state-rtl")
    }

    /// A frame strip of pick, note and send at 30 fps (`-only-testing:` this test, rows 17 and
    /// 17-motion): the composer arriving, the note, the wait and the check.
    func testCaptureStrip() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        let (sheet, source) = try await sheet(.ready(Self.crowdWithGroupPhoto), size: nil, style: nil, category: nil)
        try await Task.sleep(for: .milliseconds(500))
        window?.layoutIfNeeded()
        capture("strip-00-open")
        source.holds = true
        sheet.pick(0)
        for frame in 1...10 {
            capture(String(format: "strip-%02d-pick", frame), live: true)
            try await Task.sleep(for: .milliseconds(33))
        }
        sheet.note.text = "Saturday, 10 am?"
        try await Task.sleep(for: .milliseconds(300))
        window?.layoutIfNeeded()
        capture("strip-11-note")
        sheet.send()
        for frame in 12...16 {
            capture(String(format: "strip-%02d-send", frame), live: true)
            try await Task.sleep(for: .milliseconds(33))
        }
        source.release()
        await sheet.sendTask?.value
        for frame in 17...26 {
            capture(String(format: "strip-%02d-sent", frame), live: true)
            try await Task.sleep(for: .milliseconds(33))
        }
    }

    private static func descendants(of view: UIView) -> [UIView] {
        view.subviews + view.subviews.flatMap { descendants(of: $0) }
    }
}

private extension ShareViewController {
    /// A tap on the face at `item` of the grid.
    func pick(_ item: Int) {
        collectionView(grid, didSelectItemAt: IndexPath(item: item, section: Self.targetsSection))
    }
}
