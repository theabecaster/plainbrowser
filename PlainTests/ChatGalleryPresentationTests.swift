import BrowserCore
@testable import FeatureUI
import Foundation
import UIKit
import XCTest

/// Gallery presentations over Info (Share, MediaViewerController, Quick Look, and Info presented
/// over MessagesViewController): hosted in the Plain app so UIKit's real present and dismiss
/// completions run against a connected foreground UIWindowScene.
@MainActor
final class ChatGalleryPresentationTests: XCTestCase {
    private struct TimedOut: Error { let what: String }
    private struct UnmetRequirement: Error { let message: String }

    /// A small seeded generator: the random states are the same on every run.
    private nonisolated struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private func requireTrue(
        _ condition: Bool, _ message: @autoclosure () -> String = "",
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        guard condition else {
            let text = message()
            XCTFail(text.isEmpty ? "requirement failed" : text, file: file, line: line)
            throw UnmetRequirement(message: text)
        }
    }

    /// Waits for `start`'s callback, or fails after `seconds` (a guard against a hang only).
    private func bounded(
        _ what: String, seconds: Double = 30, recordFailure: Bool = true,
        file: StaticString = #filePath, line: UInt = #line,
        _ start: (@escaping @Sendable () -> Void) -> Void
    ) async throws {
        let (answered, signal) = AsyncStream<Bool>.makeStream()
        start {
            signal.yield(true)
            signal.finish()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            signal.yield(false)
            signal.finish()
        }
        for await came in answered {
            if came { return }
            break
        }
        if recordFailure { XCTFail("timed out: \(what)", file: file, line: line) }
        throw TimedOut(what: what)
    }

    /// Waits until `condition` holds, checked at each change Info reports (`changesForTest`: an
    /// apply, a tab's data, a close): a wait for the event, never for time. `seconds` only guards
    /// against a hang. `each` runs at every change first (a layout, so cells come and go).
    private func until(
        _ controller: ChatInfoViewController, _ what: @autoclosure () -> String, seconds: Double = 30,
        recordFailure: Bool = true, file: StaticString = #filePath, line: UInt = #line,
        each: () -> Void = {}, _ condition: () -> Bool
    ) async throws {
        each()
        if condition() { return }
        let (changes, end) = controller.changesForTest()
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { end.finish() }
        for await _ in changes {
            each()
            if condition() {
                end.finish()
                return
            }
        }
        let message = what()
        if recordFailure { XCTFail("timed out: \(message)", file: file, line: line) }
        throw TimedOut(what: message)
    }

    /// Stand-in for `UIActivityViewController`, presented through the same `ChatInfoOpenLease.open`
    /// call.
    private final class ShareStandIn: UIViewController {
        let item: Any

        init(item: Any) {
            self.item = item
            super.init(nibName: nil, bundle: nil)
            modalPresentationStyle = .popover
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }
    }

    /// Stand-in for `QLPreviewController`, presented through the same `ChatInfoOpenLease.open`
    /// call.
    private final class QuickLookStandIn: UIViewController {
        let url: URL

        init(url: URL) {
            self.url = url
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }
    }

    private func makeWindow(frame: CGRect, file: StaticString = #filePath, line: UInt = #line) throws -> UIWindow {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = try XCTUnwrap(
            scenes.first { $0.activationState == .foregroundActive }
                ?? scenes.first { $0.activationState == .foregroundInactive }
                ?? scenes.first,
            "hosted test requires a connected UIWindowScene",
            file: file,
            line: line
        )
        for existing in scene.windows { existing.endEditing(true) }
        let window = UIWindow(windowScene: scene)
        window.frame = frame
        return window
    }

    private func nextMainTurn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func settleTransitions(from root: UIViewController, seconds: Double = 5) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while ContinuousClock.now < deadline {
            var chain = [UIViewController]()
            var next: UIViewController? = root
            while let current = next {
                chain.append(current)
                next = current.presentedViewController
            }
            if let coordinator = chain.lazy.compactMap(\.transitionCoordinator).first {
                _ = try? await bounded("transition coordinator finishes", seconds: seconds, recordFailure: false) { done in
                    let scheduled = coordinator.animate(alongsideTransition: nil) { _ in done() }
                    if !scheduled { DispatchQueue.main.async { done() } }
                }
                await nextMainTurn()
                continue
            }
            if chain.contains(where: { $0.isBeingPresented || $0.isBeingDismissed }) {
                await nextMainTurn()
                continue
            }
            break
        }
    }

    private func tearDownWindow(_ window: UIWindow) async {
        if let root = window.rootViewController {
            if let info = (root as? ChatInfoViewController) ?? (root.presentedViewController as? ChatInfoViewController),
               info.leaseForTest.presenting {
                _ = try? await until(info, "in-flight presentation settles before teardown", seconds: 5, recordFailure: false) {
                    !info.leaseForTest.presenting
                }
            }
            await settleTransitions(from: root)
            if root.presentedViewController != nil {
                _ = try? await bounded("teardown dismisses presented controller", seconds: 5, recordFailure: false) { done in
                    root.dismiss(animated: false) { done() }
                }
                await settleTransitions(from: root)
            }
        }
        window.isHidden = true
        window.rootViewController = nil
        window.windowScene = nil
        CATransaction.flush()
        await nextMainTurn()
    }

    /// Presents `root` in a key window attached to the active `UIWindowScene`, flushes its initial
    /// appearance turn before running `body`, and always settles/dismisses any presentations and
    /// detaches the window before returning.
    private func withWindow(
        frame: CGRect = CGRect(x: 0, y: 0, width: 402, height: 874),
        root: UIViewController,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: @MainActor (UIWindow) async throws -> Void
    ) async throws {
        let window = try makeWindow(frame: frame, file: file, line: line)
        window.rootViewController = root
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        CATransaction.flush()
        await nextMainTurn()
        do {
            try await body(window)
            await tearDownWindow(window)
        } catch {
            await tearDownWindow(window)
            throw error
        }
    }

    /// Presents `child` over `presenter` after settling any prior transition, awaiting UIKit's
    /// presentation completion so later dismissals or child presentations are never dropped.
    private func presentOver(
        _ presenter: UIViewController, _ child: UIViewController,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        await settleTransitions(from: presenter)
        try await bounded("presented controller finishes opening", seconds: 30, file: file, line: line) { done in
            presenter.present(child, animated: false) { done() }
        }
        CATransaction.flush()
        child.view.layoutIfNeeded()
    }

    /// Info over a window, its first page read and appeared, with nothing covered. The made-up
    /// store's pictures and files are written first: written later, they change the chat mid-test
    /// (a read again, an action held), which is not what the test is about (tier1-m: the first
    /// tests of a run found no photo on disk yet).
    private func withOpenInfo(
        _ model: MessagesFixtureModel,
        _ chat: UUID,
        host: StubHost,
        now: (@MainActor () -> Date)? = nil,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: @MainActor (ChatInfoViewController, UIWindow) async throws -> Void
    ) async throws {
        await model.picturesWritten()
        let controller = ChatInfoViewController(state: ChatInfoState(model: model, conversation: chat), host: host, onFold: nil)
        controller.nowForTest = now
        controller.shareSheetForTest = { ShareStandIn(item: $0) }
        controller.quickLookForTest = { QuickLookStandIn(url: $0) }
        try await withWindow(root: controller, file: file, line: line) { window in
            let expectsAppear = window.windowScene?.activationState == .foregroundActive
            try await until(controller, "the first page is listed", file: file, line: line, each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                (!expectsAppear || controller.hasAppearedForTest)
                    && !controller.listedForTest.isEmpty && !controller.readingForTest
            }
            controller.view.layoutIfNeeded()
            controller.collectionView.layoutIfNeeded()
            try await body(controller, window)
        }
    }

    /// Brings the Links tab's rows under Info's header on screen: the first rows (a pin, the
    /// chat's own addresses) have no picture, Trail Crew's cards below do (tier1-n: no decode
    /// began with only the first rows on screen). Waits until their pictures are being decoded:
    /// a decode starts as its row is configured.
    private func showPicturedLinks(
        _ controller: ChatInfoViewController,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let list = controller.collectionView!
        controller.view.layoutIfNeeded()
        list.layoutIfNeeded()
        list.contentOffset.y = min(max(0, list.contentSize.height - list.bounds.height), list.contentOffset.y + list.bounds.height * 0.6)
        list.layoutIfNeeded()
        try await until(controller, "link pictures are being decoded", file: file, line: line, each: {
            controller.view.layoutIfNeeded()
            list.layoutIfNeeded()
        }) {
            controller.linkDecodes > 0
        }
    }

    private enum Opened: String, CaseIterable, Sendable { case share, viewer, quickLook, saveAskingPhotos }

    /// Photos' question in a test: Save waits on it until the test answers.
    @MainActor private final class PhotosQuestion {
        var answer: CheckedContinuation<Void, Never>?
        var asked: (@Sendable () -> Void)?
        func ask() async {
            await withCheckedContinuation { answer = $0; asked?() }
        }
    }

    /// Whatever is open over Info closes once its item is covered (a Hide from another phone,
    /// Hide Media): the share sheet, the viewer, Quick Look; a Save still waiting on Photos'
    /// question saves nothing (review code-9, independent 6 and 9).
    func testWhatIsOpenClosesWhenItsItemIsCovered() async throws {
        for opened in Opened.allCases {
            try await runWhatIsOpenClosesWhenItsItemIsCovered(opened)
        }
    }

    private func runWhatIsOpenClosesWhenItsItemIsCovered(_ opened: Opened) async throws {
        let model = MessagesFixtureModel(.hidden)
        let chat = MessagesFixtureModel.MediaConversation.ivy
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            let readyPhoto = controller.listedForTest.first { $0.media?.state == .ready && $0.media?.file != nil }
            let photo = try XCTUnwrap(readyPhoto)
            var item = photo
            var saved: Bool?
            let photos = PhotosQuestion()
            switch opened {
            case .share:
                controller.shareForTest(item.id)
                // The sheet is presented on a later turn: waited for as Info reports it shown.
                try await until(controller, "Share opens (\(controller.shareOutcomeForTest))") { controller.presentedViewController is ShareStandIn }
                let sheet = try XCTUnwrap(controller.presentedViewController as? ShareStandIn)
                XCTAssertEqual(sheet.item as? URL, item.media?.file)
            case .viewer:
                controller.tapForTest(item.id)
                try await until(controller, "the viewer opens") { controller.presentedViewController is MediaViewerController }
            case .quickLook:
                controller.pickForTest(.files)
                try await until(controller, "Files is listed", each: {
                    controller.view.layoutIfNeeded()
                    controller.collectionView.layoutIfNeeded()
                }) {
                    controller.selectedTab == .files && !controller.readingForTest && controller.listedForTest.contains { $0.file != nil }
                }
                let readyFile = controller.listedForTest.first { $0.file?.state == .ready && $0.file?.file != nil }
                item = try XCTUnwrap(readyFile)
                controller.tapForTest(item.id)
                try await until(controller, "Quick Look opens") { controller.presentedViewController is QuickLookStandIn }
                let preview = try XCTUnwrap(controller.presentedViewController as? QuickLookStandIn)
                XCTAssertEqual(preview.url, item.file?.file)
            case .saveAskingPhotos:
                try await bounded("Photos asks") { done in
                    photos.asked = done
                    controller.saveForTest(item.id, photos: { await photos.ask() }) { saved = $0 }
                }
            }
            host.covered = [item.message]
            host.changed?()
            let stillListed = controller.listedForTest.contains { $0.message == item.message }
            XCTAssertFalse(stillListed)
            if opened == .saveAskingPhotos {
                // Photos says yes after the cover: the gate refuses, nothing is saved.
                photos.answer?.resume()
                try await until(controller, "Save is answered") { saved != nil }
                XCTAssertEqual(saved, false)
            } else {
                try await until(controller, "what is open closes") { controller.presentedViewController == nil }
            }
        }
    }

    /// A second open while one is opening is dropped, and a cover that lands while Share is
    /// still being presented hides it in the same turn, then closes it (review code-14,
    /// independent 11).
    func testACoverWhileShareOpensHidesItAtOnce() async throws {
        let model = MessagesFixtureModel(.hidden)
        let chat = MessagesFixtureModel.MediaConversation.ivy
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            let photos = controller.listedForTest.filter { $0.media?.state == .ready && $0.media?.file != nil }
            let first = try XCTUnwrap(photos.first)
            let secondPhoto = photos.first { $0.message != first.message }
            let second = try XCTUnwrap(secondPhoto)
            controller.shareForTest(first.id)
            XCTAssertEqual(controller.shareOutcomeForTest, "presented")
            controller.shareForTest(second.id)
            XCTAssertEqual(controller.shareOutcomeForTest, "something else is open", "one open at a time")
            host.covered = [first.message]
            host.changed?()
            let hiddenInTurn = controller.presentedViewController.map { $0.view.alpha == 0 } ?? true
            XCTAssertTrue(hiddenInTurn, "hidden in the turn the cover lands")
            try await until(controller, "Share closes") { controller.presentedViewController == nil }
        }
    }

    /// Saves issued in a random run, and their answers.
    @MainActor private final class SaveLog {
        var entries: [(id: String, goneThen: Bool, answer: Bool?)] = []
    }

    /// One owner for what acts on or stays open over an item (lead, 2026-12-11; findings class A,
    /// ten rounds): random runs of taps, Share, Save, Pin, Quick Look, closes by hand, Undo
    /// Sends, covers and uncovers, with the model's reads held and let go at random. After every
    /// step that settles: nothing is open for an item gone or covered, and no action issued on an
    /// item already gone or covered ran (a Save saved nothing, a Pin pinned nothing).
    func testNothingActsOnOrStaysOpenForAGoneItemSeed1() async throws {
        try await runNothingActsOnOrStaysOpenForAGoneItem(1)
    }

    func testNothingActsOnOrStaysOpenForAGoneItemSeed2() async throws {
        try await runNothingActsOnOrStaysOpenForAGoneItem(2)
    }

    func testNothingActsOnOrStaysOpenForAGoneItemSeed3() async throws {
        try await runNothingActsOnOrStaysOpenForAGoneItem(3)
    }

    func testNothingActsOnOrStaysOpenForAGoneItemSeed4() async throws {
        try await runNothingActsOnOrStaysOpenForAGoneItem(4)
    }

    func testNothingActsOnOrStaysOpenForAGoneItemSeed5() async throws {
        try await runNothingActsOnOrStaysOpenForAGoneItem(5)
    }

    func testNothingActsOnOrStaysOpenForAGoneItemSeed6() async throws {
        try await runNothingActsOnOrStaysOpenForAGoneItem(6)
    }

    private func runNothingActsOnOrStaysOpenForAGoneItem(_ seed: UInt64) async throws {
        var random = SplitMix(seed: seed &* 0x9e37_79b9)
        let model = MessagesFixtureModel(.hidden)
        let chat = MessagesFixtureModel.MediaConversation.ivy
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            defer { model.holdsGalleryReads = false }
            var unsent = Set<UUID>()
            // What each action was issued on, and the item's state then.
            let saves = SaveLog()
            var pins: [(id: String, goneThen: Bool)] = []
            @MainActor func gone(_ message: UUID) -> Bool { unsent.contains(message) || host.covered.contains(message) }
            @MainActor func pick() -> ChatGalleryItem? {
                let listed = controller.listedForTest.sorted { $0.id < $1.id }
                return listed.isEmpty ? nil : listed[Int.random(in: 0..<listed.count, using: &random)]
            }
            @MainActor func settle(_ step: Int) async throws {
                model.holdsGalleryReads = false
                try await until(
                    controller,
                    "seed \(seed) step \(step) settles (reading=\(controller.readingForTest) held=\(controller.heldForTest) presenting=\(controller.leaseForTest.presenting) unansweredSaves=\(saves.entries.filter { $0.answer == nil }.count))",
                    each: {
                        controller.view.layoutIfNeeded()
                        controller.collectionView.layoutIfNeeded()
                    }
                ) {
                    !controller.readingForTest && controller.heldForTest == 0 && !controller.leaseForTest.presenting
                        && saves.entries.allSatisfy { $0.answer != nil }
                }
                // Nothing open over Info that the lease does not own (an orphan skips no check).
                if let presented = controller.presentedViewController, !presented.isBeingDismissed, presented.view.alpha > 0 {
                    XCTAssertTrue(controller.leaseForTest.isOpen && controller.leaseForTest.holds != nil, "seed \(seed) step \(step): \(type(of: presented)) open with no lease")
                }
                // Nothing open for an item gone or covered.
                if controller.leaseForTest.isOpen, let holds = controller.leaseForTest.holds {
                    switch holds {
                    case .item(let id):
                        let listedItem = controller.listedForTest.first { $0.id == id }
                        let item = try XCTUnwrap(listedItem, "seed \(seed) step \(step): open for an unlisted item")
                        XCTAssertFalse(gone(item.message), "seed \(seed) step \(step): open for a gone or covered item")
                    case .viewer:
                        let held = controller.viewerForTest?.messages ?? []
                        let allPresent = held.allSatisfy { !gone($0) }
                        XCTAssertTrue(allPresent, "seed \(seed) step \(step): the viewer holds a gone or covered photo")
                        // Its pages are the list's, as it stands (no photo gone before it opened).
                        let listedMedia = Set(controller.listedForTest.compactMap { $0.media?.id })
                        XCTAssertTrue(controller.viewerForTest?.mediaIDs.isSubset(of: listedMedia) ?? true, "seed \(seed) step \(step): the viewer pages to an unlisted photo")
                    }
                }
                // No action issued on a gone item ran.
                for save in saves.entries where save.goneThen { XCTAssertEqual(save.answer, false, "seed \(seed) step \(step): saved \(save.id) after it went") }
                for pin in pins where pin.goneThen {
                    XCTAssertNotEqual(model.galleryPins[chat]?.contains(pin.id), true, "seed \(seed) step \(step): pinned \(pin.id) after it went")
                }
            }
            for step in 0..<60 {
                switch Int.random(in: 0..<12, using: &random) {
                case 0, 1:
                    if let item = pick() { controller.tapForTest(item.id) }
                case 2:
                    if let item = pick() { controller.shareForTest(item.id) }
                case 3:
                    if let item = pick(), item.media?.file != nil {
                        let at = saves.entries.count
                        saves.entries.append((item.id, gone(item.message), nil))
                        controller.saveForTest(item.id) { saves.entries[at].answer = $0 }
                    }
                case 4:
                    if let item = pick(), !item.isPinned, model.galleryPins[chat]?.contains(item.id) != true {
                        pins.append((item.id, gone(item.message)))
                        controller.pinForTest(item.id, true)
                    }
                case 5:
                    if let item = pick(), !gone(item.message) {
                        unsent.insert(item.message)
                        model.unsend(item.message, in: chat)
                    }
                case 6:
                    if let item = pick() {
                        host.covered.insert(item.message)
                        host.changed?()
                        // A cover takes effect in its own turn: whatever holds it is hidden at once.
                        if case .item(let id)? = controller.leaseForTest.holds, id == item.id {
                            XCTFail("seed \(seed) step \(step): the lease still holds a covered item")
                        }
                        if let presented = controller.presentedViewController, presented.view.alpha > 0, let viewer = presented as? MediaViewerController,
                           viewer.messages.contains(item.message) {
                            XCTFail("seed \(seed) step \(step): the viewer still shows a covered photo")
                        }
                    }
                case 7:
                    if let message = host.covered.randomElement(using: &random) {
                        host.covered.remove(message)
                        host.changed?()
                    }
                case 8:
                    model.holdsGalleryReads.toggle()
                case 9:
                    // Closed by hand.
                    controller.presentedViewController?.dismiss(animated: false)
                case 10:
                    controller.pickForTest([ChatGalleryTab.media, .files][Int.random(in: 0..<2, using: &random)])
                default:
                    try await settle(step)
                }
            }
            try await settle(60)
        }
    }

    /// A photo covered in the visit after its decode tasks have passed every main-actor check and
    /// entered their detached closures has its revocable tickets invalidated synchronously on the
    /// visit revision (`host.changed`), so tile stand-in, tile picture, and viewer full decodes
    /// enter no decoder, deliver and assign no image, and cache nothing (independent review 13;
    /// review round 1, 3.3–3.4; review round 2, 3.2–3.3; review round 3, 3.1).
    func testADecodeAsksTheVisitAsItBegins() async throws {
        let model = MessagesFixtureModel(.media)
        let chat = MessagesFixtureModel.MediaConversation.photos
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            defer {
                controller.holdsDecodesForTest = false
                controller.heldDecodeMediaIDForTest = nil
            }
            let openCandidate = controller.listedForTest.first {
                $0.media?.kind == .photo && $0.media?.state == .ready && $0.media?.file != nil && controller.cellForTest($0.id) != nil
            }
            let openItem = try XCTUnwrap(openCandidate)
            let openMedia = try XCTUnwrap(openItem.media)
            let coveredCandidate = controller.listedForTest
                .filter {
                    $0.message != openItem.message && $0.media?.kind == .photo && $0.media?.state == .ready
                        && $0.media?.file != nil && $0.media?.thumb != nil && controller.cellForTest($0.id) == nil
                }
                .min { $0.date < $1.date }
            let coveredItem = try XCTUnwrap(coveredCandidate)
            let coveredMedia = try XCTUnwrap(coveredItem.media)
            XCTAssertTrue(controller.mayDecodeForTest(coveredMedia.id), "listed and shown: its picture may be made")
            XCTAssertFalse(controller.mayDecodeForTest("not-listed"), "never listed: no picture")
            XCTAssertEqual(controller.decodesStartedForTest(coveredMedia.id), .init(), "below the fold: no decode scheduled yet")
            XCTAssertEqual(controller.decoderEntriesForTest(coveredMedia.id), .init(), "below the fold: no decoder entry yet")
            XCTAssertFalse(controller.hasCachedPictureForTest(coveredMedia), "below the fold: nothing cached yet")

            // Open the viewer on an uncovered photo first while decodes run freely.
            controller.tapForTest(openItem.id)
            try await until(controller, "the viewer opens") {
                controller.viewerForTest != nil && !controller.leaseForTest.presenting
            }
            let viewer = try XCTUnwrap(controller.viewerForTest)
            XCTAssertTrue(viewer.pageToForTest(openMedia.id), "viewer shows uncovered photo")
            XCTAssertGreaterThan(controller.decodesStartedForTest(openMedia.id).viewerFull, 0, "viewer starts full decode for uncovered photo")

            // Hold accepted decode tasks inside their detached closures (past every main-actor check,
            // before checking `ticket.isValid` and entering the decoder), then request tile stand-in,
            // tile picture, and viewer full picture while still uncovered.
            controller.heldDecodeMediaIDForTest = coveredMedia.id
            controller.holdsDecodesForTest = true
            XCTAssertTrue(controller.scrollToItemForTest(coveredItem.id), "uncovered tile scrolled on screen")
            let tileCell = try XCTUnwrap(controller.cellForTest(coveredItem.id) as? ChatGalleryTileCell)
            XCTAssertTrue(viewer.pageToForTest(coveredMedia.id), "paged viewer to uncovered item")
            try await until(controller, "tile thumb, tile picture, and viewer full decodes are held inside detached closures") {
                let held = controller.decodesHeldForTest(coveredMedia.id)
                return held.thumb >= 2 && held.load >= 1 && held.viewerFull >= 1
            }
            XCTAssertEqual(controller.decoderEntriesForTest(coveredMedia.id), .init(), "held before any decoder entry")
            XCTAssertEqual(controller.imagesDeliveredForTest(coveredMedia.id), .init(), "no image delivered while held")

            // Cover the item in the live visit and signal the visit revision while every decode is
            // already inside its detached closure past every main-actor check: tickets are invalidated
            // synchronously on main.
            host.covered = [coveredItem.message]
            host.changed?()
            XCTAssertFalse(controller.mayDecodeForTest(coveredMedia.id), "covered in live visit: gate refuses")
            XCTAssertTrue(controller.mayDecodeForTest(openMedia.id), "uncovered item may still decode")

            // Release the detached holds: every detached closure checks `ticket.isValid` at entry,
            // skips decoding, returns nil, and delivers/caches nothing.
            controller.holdsDecodesForTest = false
            try await until(controller, "all held detached decodes finish refused without entering any decoder") {
                let refused = controller.decodesRefusedForTest(coveredMedia.id)
                return controller.activeDecodesForTest(coveredMedia.id) == 0
                    && refused.thumb >= 2 && refused.load >= 1 && refused.viewerFull >= 1
                    && controller.presentedViewController == nil
            }
            XCTAssertEqual(controller.decoderEntriesForTest(coveredMedia.id), .init(), "zero decoder entries after cover inside detached closure")
            XCTAssertEqual(controller.imagesDeliveredForTest(coveredMedia.id), .init(), "zero images delivered for newly covered photo")
            XCTAssertFalse(controller.hasCachedPictureForTest(coveredMedia), "nothing cached for newly covered photo")
            let leftList = !controller.listedForTest.contains { $0.id == coveredItem.id }
            XCTAssertTrue(leftList, "covered item left the list")
            if tileCell.tile.item?.id == coveredMedia.id {
                XCTAssertNil(tileCell.tile.imageView.image, "tile received no image")
            }
            XCTAssertNil(viewer.pageImageForTest(coveredMedia.id), "viewer page received no image")
        }
    }

    /// A previously decoded and cached picture is never delivered to a tile or viewer page once
    /// the live visit covers its message, even before Info observes the visit change
    /// (review round 2, 3.2–3.3).
    func testACachedPictureIsNotDeliveredOnceCovered() async throws {
        let model = MessagesFixtureModel(.media)
        let chat = MessagesFixtureModel.MediaConversation.photos
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            let openCandidate = controller.listedForTest.first {
                $0.media?.kind == .photo && $0.media?.state == .ready && $0.media?.file != nil && controller.cellForTest($0.id) != nil
            }
            let openItem = try XCTUnwrap(openCandidate)
            let openMedia = try XCTUnwrap(openItem.media)
            let targetCandidate = controller.listedForTest
                .filter {
                    $0.message != openItem.message && $0.media?.kind == .photo && $0.media?.state == .ready
                        && $0.media?.file != nil && $0.media?.thumb != nil && controller.cellForTest($0.id) == nil
                }
                .min { $0.date < $1.date }
            let targetItem = try XCTUnwrap(targetCandidate)
            let targetMedia = try XCTUnwrap(targetItem.media)

            // Decode and cache the photo on its tile while uncovered.
            XCTAssertTrue(controller.scrollToItemForTest(targetItem.id))
            try await until(controller, "uncovered photo decodes and caches its tile picture", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                controller.decoderEntriesForTest(targetMedia.id).load > 0
                    && controller.activeDecodesForTest(targetMedia.id) == 0
                    && controller.hasCachedPictureForTest(targetMedia)
                    && (controller.cellForTest(targetItem.id) as? ChatGalleryTileCell)?.tile.imageView.image != nil
            }

            // Scroll back to top so the tile leaves the screen, open the viewer and decode the photo on
            // its viewer page while uncovered too, then page away so its viewer cell leaves the screen.
            @MainActor func scrollToTop() {
                let top = -controller.collectionView.adjustedContentInset.top
                controller.collectionView.setContentOffset(CGPoint(x: 0, y: top), animated: false)
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
                CATransaction.flush()
            }
            scrollToTop()
            let leaveDeadline = ContinuousClock.now.advanced(by: .seconds(5))
            while controller.cellForTest(targetItem.id) != nil && ContinuousClock.now < leaveDeadline {
                await nextMainTurn()
                scrollToTop()
            }
            try requireTrue(controller.cellForTest(targetItem.id) == nil, "tile left the screen before cover")

            await settleTransitions(from: controller)
            controller.tapForTest(openItem.id)
            try await until(controller, "the viewer opens") {
                controller.viewerForTest != nil && !controller.leaseForTest.presenting
            }
            await settleTransitions(from: controller)
            let viewer = try XCTUnwrap(controller.viewerForTest)
            XCTAssertTrue(viewer.pageToForTest(targetMedia.id))
            try await until(controller, "uncovered viewer page decodes its picture") {
                controller.decoderEntriesForTest(targetMedia.id).viewerFull > 0
                    && controller.activeDecodesForTest(targetMedia.id) == 0
                    && viewer.pageImageForTest(targetMedia.id) != nil
            }
            XCTAssertTrue(viewer.pageToForTest(openMedia.id))
            CATransaction.flush()
            let pageLeaveDeadline = ContinuousClock.now.advanced(by: .seconds(5))
            while viewer.pageImageForTest(targetMedia.id) != nil && ContinuousClock.now < pageLeaveDeadline {
                await nextMainTurn()
                viewer.pageToForTest(openMedia.id)
                CATransaction.flush()
            }
            let entriesBeforeCover = controller.decoderEntriesForTest(targetMedia.id)

            // Cover the message in the live visit without telling Info.
            host.covered = [targetItem.message]
            XCTAssertFalse(controller.mayDecodeForTest(targetMedia.id))
            XCTAssertTrue(controller.hasCachedPictureForTest(targetMedia), "cache still holds the earlier image")

            // Redisplay the tile and viewer page: cache delivery is gated, so no image is assigned and
            // no new decode enters.
            XCTAssertTrue(controller.scrollToItemForTest(targetItem.id))
            let redisplayedTile = try XCTUnwrap(controller.cellForTest(targetItem.id) as? ChatGalleryTileCell)
            XCTAssertNil(redisplayedTile.tile.imageView.image, "cached image is not delivered to newly covered tile")
            XCTAssertTrue(viewer.pageToForTest(targetMedia.id))
            XCTAssertNil(viewer.pageImageForTest(targetMedia.id), "cached image is not delivered to newly covered viewer page")
            XCTAssertEqual(controller.decoderEntriesForTest(targetMedia.id), entriesBeforeCover)
            await settleTransitions(from: controller)
            try await bounded("viewer closes") { done in
                viewer.dismiss(animated: false) { done() }
            }
            await settleTransitions(from: controller)
        }
    }

    /// The viewer's next page returns even when the page's list apply lands before the viewer
    /// registers its continuation (review round 1, 3.5).
    func testTheViewersNextPageArrivesWhenTheListAppliesFirst() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            let firstPhotoCandidate = controller.listedForTest.first {
                $0.isPinned && $0.media?.state == .ready && $0.media?.file != nil
            }
            let firstPhoto = try XCTUnwrap(firstPhotoCandidate)
            controller.tapForTest(firstPhoto.id)
            try await until(controller, "the viewer opens") {
                controller.viewerForTest != nil && !controller.leaseForTest.presenting
            }
            let viewer = try XCTUnwrap(controller.viewerForTest)
            let loadMore = try XCTUnwrap(viewer.loadMore)
            let listedBefore = controller.listedForTest.count
            let appliesBefore = controller.listAppliesCountForTest
            // Hold nothing; let the page's list apply finish before the provider calls `nextListApply`.
            controller.beforeViewerWaitsForApplyForTest = { [weak self, weak controller] in
                guard let self, let controller else { return }
                try? await self.until(controller, "the page's apply landed first") {
                    controller.listAppliesCountForTest > appliesBefore && controller.listedForTest.count > listedBefore
                }
            }
            var fresh: [MediaViewerItem]?
            try await bounded("viewer's next page arrives without hanging", seconds: 5) { done in
                Task { @MainActor in
                    fresh = await loadMore()
                    done()
                }
            }
            let arrived = try XCTUnwrap(fresh)
            XCTAssertFalse(arrived.isEmpty, "the new page's photos arrived")
            XCTAssertGreaterThan(controller.listedForTest.count, listedBefore)
        }
    }

    private enum GateAction: String, CaseIterable, Sendable { case tap, save, share, pin }
    private enum ReadPhase: String, CaseIterable, Sendable { case settled, changeNotTakenIn, readUnderWay }

    /// Every action on an item goes through Info's one gate (lead, review code-10): a tap, Save's
    /// permission, Share and Pin, at each phase of a read. Settled, it runs at once. While a
    /// change the model published is not taken in yet, or a read again is under way, it is held,
    /// then runs once the read lands, on the item as it is then: an item whose message was
    /// unsent meanwhile is refused and nothing of the action happens.
    func testAnActionWaitsForTheReadAndRunsOnlyOnWhatIsStillThere() async throws {
        for action in GateAction.allCases {
            for phase in ReadPhase.allCases {
                try await runAnActionWaitsForTheReadAndRunsOnlyOnWhatIsStillThere(action, phase)
            }
        }
    }

    private func runAnActionWaitsForTheReadAndRunsOnlyOnWhatIsStillThere(_ action: GateAction, _ phase: ReadPhase) async throws {
        for itemGoes in [false, true] {
            let model = MessagesFixtureModel(.hidden)
            let chat = MessagesFixtureModel.MediaConversation.ivy
            let host = StubHost()
            host.hidesMedia = false
            try await withOpenInfo(model, chat, host: host) { controller, _ in
                defer { model.holdsGalleryReads = false }
                let media = controller.listedForTest.filter { $0.media != nil }
                // Save needs the photo here (its file), as the menu offers it only then.
                let readyMedia = media.first { $0.media?.state == .ready && $0.media?.file != nil }
                let item = try XCTUnwrap(readyMedia)
                let otherItem = controller.listedForTest.first { $0.message != item.message }
                let other = try XCTUnwrap(otherItem)
                let what = "\(action) \(phase) \(itemGoes ? "gone" : "kept")"
                // The change: the item's message unsent, or another item pinned (the item stays).
                let change = {
                    if itemGoes { model.unsend(item.message, in: chat) } else { model.setGalleryPinned(true, item: other, in: chat) }
                }
                switch phase {
                case .settled:
                    change()
                    try await until(controller, "the change is read") { !controller.readingForTest }
                    let itemListed = controller.listedForTest.contains { $0.id == item.id }
                    XCTAssertNotEqual(itemListed, itemGoes, "\(what): the list has the change")
                case .changeNotTakenIn:
                    change()
                    XCTAssertTrue(controller.changeUnreadForTest, "\(what): Info has not taken the change in yet")
                case .readUnderWay:
                    model.holdsGalleryReads = true
                    change()
                    try await until(controller, "the read again starts") { controller.refreshingForTest }
                    XCTAssertTrue(!controller.changeUnreadForTest && controller.readingForTest, "\(what): a read again is under way")
                }
                let traced = controller.gateTraceForTest.count
                var saved: Bool?
                switch action {
                case .tap: controller.tapForTest(item.id)
                case .save: controller.saveForTest(item.id) { saved = $0 }
                case .share: controller.shareForTest(item.id)
                case .pin: controller.pinForTest(item.id, true)
                }
                if phase != .settled {
                    XCTAssertEqual(controller.heldForTest, 1, "\(what): held at the gate")
                    XCTAssertTrue(controller.gateTraceForTest.count == traced && saved == nil, "\(what): nothing ran yet")
                    model.holdsGalleryReads = false
                    try await until(controller, "the read lands and the gate lets go") {
                        controller.heldForTest == 0 && controller.gateTraceForTest.count > traced
                    }
                }
                // Save then asks its permission through `gated`: its answer comes on a later turn.
                if action == .save { try await until(controller, "\(what): Save answered") { saved != nil } }
                let trace = try XCTUnwrap(controller.gateTraceForTest.last)
                XCTAssertTrue(trace.id == item.id && trace.ran == !itemGoes, "\(what): \(trace.ran ? "ran" : "refused")")
                // What the action does, only when it ran.
                switch action {
                case .tap:
                    XCTAssertEqual(controller.presentedViewController != nil || controller.openWhenHereForTest == item.id, !itemGoes, "\(what)")
                case .save:
                    XCTAssertEqual(saved, !itemGoes, "\(what)")
                case .share:
                    if !itemGoes {
                        try await until(controller, "\(what): Share opens (\(controller.shareOutcomeForTest))") { controller.presentedViewController is ShareStandIn }
                        XCTAssertEqual((controller.presentedViewController as? ShareStandIn)?.item as? URL, item.media?.file, "\(what)")
                    } else {
                        XCTAssertNil(controller.presentedViewController, "\(what)")
                    }
                case .pin:
                    XCTAssertEqual(model.galleryPins[chat]?.contains(item.id) ?? false, !itemGoes, "\(what)")
                }
            }
        }
    }

    /// Share's sheet is anchored to the item's cell where it is when the sheet opens, brought on
    /// screen when it is listed but scrolled away (an iPad's sheet needs its place; independent
    /// review 7).
    func testShareAnchorsToTheItemsCellAsItIsNow() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            // The Links tab (an address is always here to share), one listed but not on screen.
            controller.pickForTest(.links)
            try await until(controller, "the Links tab is listed", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                controller.selectedTab == .links && !controller.readingForTest && controller.listedForTest.count > 20
                    && controller.listedForTest.allSatisfy { $0.link != nil }
            }
            let offscreenItem = controller.listedForTest.first { controller.cellForTest($0.id) == nil }
            let away = try XCTUnwrap(offscreenItem)
            controller.shareForTest(away.id)
            try await until(controller, "Share opens (\(controller.shareOutcomeForTest))") { controller.presentedViewController is ShareStandIn }
            let sheet = try XCTUnwrap(controller.presentedViewController as? ShareStandIn)
            let cell = try XCTUnwrap(controller.cellForTest(away.id), "brought on screen")
            let popover = try XCTUnwrap(sheet.popoverPresentationController)
            XCTAssertTrue(popover.sourceView === cell)
            let expectedURL = away.link.map { LinkTracking.cleaned($0.url, for: .sharing) }
            XCTAssertEqual(sheet.item as? URL, expectedURL)
        }
    }

    /// Captures a link or card's late opener synchronously at `tapped(_:)`, before `gate(id)`
    /// finishes its read, and routes the open after Info closes through that opener rather than
    /// the plain `onOpenLink` / `onOpenPost` callbacks (side-pane intent gate).
    @MainActor private final class OpenerLog {
        var takenCount = 0
        var plainLinks: [URL] = []
        var plainPosts: [MessagesPost] = []
        var lateLinks: [URL] = []
        var latePosts: [MessagesPost] = []
        var onLateLink: (@MainActor () -> Void)?
        var onLatePost: (@MainActor () -> Void)?
    }

    func testLinkTapTakesOpenerBeforeGateReadAndOpensThroughIt() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let address = "https://alltrails.com/trail/tam"
        let cardMessage = MessagesFixtureModel.id(3204)
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            defer { model.holdsGalleryReads = false }
            controller.pickForTest(.links)
            try await until(controller, "the chat's link and card are listed", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                controller.selectedTab == .links && !controller.readingForTest
                    && controller.listedForTest.contains { $0.link?.url.absoluteString == address }
                    && controller.listedForTest.contains { $0.message == cardMessage && $0.link?.isCard == true }
            }
            let foundLinkItem = controller.listedForTest.first { $0.link?.url.absoluteString == address }
            let linkItem = try XCTUnwrap(foundLinkItem)
            let foundCardItem = controller.listedForTest.first { $0.message == cardMessage && $0.link?.isCard == true }
            let cardItem = try XCTUnwrap(foundCardItem)
            let foundOther = controller.listedForTest.first { $0.id != linkItem.id && $0.id != cardItem.id && !$0.isPinned }
            let other = try XCTUnwrap(foundOther)

            // Hold gallery reads and publish a change so `gate(id)` must await a store read.
            model.holdsGalleryReads = true
            model.setGalleryPinned(true, item: other, in: chat)
            XCTAssertEqual(host.openerTakenCount, 0)

            controller.tapForTest(linkItem.id)
            // Taken synchronously during `tapped(_:)`, before the held gate read completes.
            XCTAssertEqual(host.openerTakenCount, 1, "opener is captured at the tap, before the gate read finishes")
            XCTAssertEqual(controller.heldForTest, 1, "tap is held at the gate while the read waits")
            XCTAssertNil(host.opened, "galleryOpen waits until the gate read completes")

            model.holdsGalleryReads = false
            try await until(controller, "the tap opens the link") { host.opened != nil }
            XCTAssertEqual(host.openerTakenCount, 1, "no second opener is captured after the gate read")
            let openedLink = try XCTUnwrap(host.opened)
            XCTAssertEqual(openedLink.link.url.absoluteString, address)
            openedLink.opener.openLink(openedLink.link.url)
            let openedURLs = host.openedViaOpenerLinks.map(\.absoluteString)
            XCTAssertEqual(openedURLs, [address])

            // Same synchronous pre-gate capture for a post card tap.
            host.opened = nil
            try await until(controller, "the pin refresh settles") { !controller.readingForTest }
            model.holdsGalleryReads = true
            model.setGalleryPinned(false, item: other, in: chat)
            controller.tapForTest(cardItem.id)
            XCTAssertEqual(host.openerTakenCount, 2, "card tap captures its opener before the gate read finishes")
            XCTAssertNil(host.opened)
            model.holdsGalleryReads = false
            try await until(controller, "the tap opens the card") { host.opened != nil }
            XCTAssertEqual(host.openerTakenCount, 2)
            XCTAssertEqual(host.opened?.link.isCard, true)
        }

        // End-to-end through `MessagesViewController` + `ChatGalleryBridge` + `ConversationViewController`:
        // the link and post opens after Info closes go through `takeLateOpener`, never `onOpenLink`/`onOpenPost`.
        let model2 = MessagesFixtureModel(.gallery)
        defer { model2.holdsGalleryReads = false }
        await model2.picturesWritten()
        let log = OpenerLog()
        let messages = MessagesViewController(model: model2, style: .pane)
        messages.onOpenLink = { log.plainLinks.append($0) }
        messages.onOpenPost = { log.plainPosts.append($0) }
        messages.takeLateOpener = {
            log.takenCount += 1
            return MessagesLateOpener(
                openLink: { url in
                    log.lateLinks.append(url)
                    log.onLateLink?()
                },
                openPost: { post in
                    log.latePosts.append(post)
                    log.onLatePost?()
                }
            )
        }
        try await withWindow(root: messages) { messagesWindow in
            let conversation = ConversationViewController(conversation: chat, model: model2, host: messages)
            conversation.loadViewIfNeeded()
            conversation.view.frame = messagesWindow.bounds
            conversation.view.layoutIfNeeded()
            let bridge = ChatGalleryBridge(messages: messages, conversation: conversation)

            let linkInfo = ChatInfoViewController(state: ChatInfoState(model: model2, conversation: chat), host: bridge, onFold: nil)
            try await presentOver(messages, linkInfo)
            linkInfo.pickForTest(.links)
            try await until(linkInfo, "link is listed in presented Info", each: {
                linkInfo.view.layoutIfNeeded()
                linkInfo.collectionView.layoutIfNeeded()
            }) {
                linkInfo.selectedTab == .links && !linkInfo.readingForTest
                    && linkInfo.listedForTest.contains { $0.link?.url.absoluteString == address }
            }
            let foundLinkItem2 = linkInfo.listedForTest.first { $0.link?.url.absoluteString == address }
            let linkItem2 = try XCTUnwrap(foundLinkItem2)
            let foundOther2 = linkInfo.listedForTest.first { $0.id != linkItem2.id && $0.message != cardMessage && !$0.isPinned }
            let other2 = try XCTUnwrap(foundOther2)
            model2.holdsGalleryReads = true
            model2.setGalleryPinned(true, item: other2, in: chat)
            linkInfo.tapForTest(linkItem2.id)
            XCTAssertEqual(log.takenCount, 1, "MessagesViewController.takeLateOpener is called during tap before gate read completes")
            XCTAssertTrue(log.lateLinks.isEmpty && log.plainLinks.isEmpty)
            try await bounded("gallery link opens through late opener after Info closes") { done in
                log.onLateLink = { done() }
                model2.holdsGalleryReads = false
            }
            log.onLateLink = nil
            XCTAssertEqual(log.takenCount, 1)
            let lateLinkURLs = log.lateLinks.map(\.absoluteString)
            XCTAssertEqual(lateLinkURLs, [address])
            XCTAssertTrue(log.plainLinks.isEmpty, "link open must go through the captured opener, not plain onOpenLink")

            let cardInfo = ChatInfoViewController(state: ChatInfoState(model: model2, conversation: chat), host: bridge, onFold: nil)
            try await presentOver(messages, cardInfo)
            cardInfo.pickForTest(.links)
            try await until(cardInfo, "card is listed in presented Info", each: {
                cardInfo.view.layoutIfNeeded()
                cardInfo.collectionView.layoutIfNeeded()
            }) {
                cardInfo.selectedTab == .links && !cardInfo.readingForTest
                    && cardInfo.listedForTest.contains { $0.message == cardMessage && $0.link?.isCard == true }
            }
            let foundCardItem2 = cardInfo.listedForTest.first { $0.message == cardMessage && $0.link?.isCard == true }
            let cardItem2 = try XCTUnwrap(foundCardItem2)
            model2.holdsGalleryReads = true
            model2.setGalleryPinned(false, item: other2, in: chat)
            cardInfo.tapForTest(cardItem2.id)
            XCTAssertEqual(log.takenCount, 2, "card tap calls takeLateOpener during tap before gate read completes")
            XCTAssertTrue(log.latePosts.isEmpty && log.plainPosts.isEmpty)
            try await bounded("gallery post opens through late opener after Info closes") { done in
                log.onLatePost = { done() }
                model2.holdsGalleryReads = false
            }
            log.onLatePost = nil
            XCTAssertEqual(log.takenCount, 2)
            let latePostURLs = log.latePosts.map(\.card.url)
            XCTAssertEqual(latePostURLs, [MessagesFixtureModel.cards[1].url])
            XCTAssertTrue(log.plainPosts.isEmpty, "post open must go through the captured opener, not plain onOpenPost")
        }
    }

    /// Share open for one address closes when an edit takes that address out, though its message
    /// stays listed with another (independent review 10: what is open follows its item, not its
    /// message).
    func testShareClosesWhenItsAddressIsEditedOut() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            let first = "https://alltrails.com/trail/tam", second = "https://example.org/route"
            controller.pickForTest(.links)
            try await until(controller, "the chat's own link is listed", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                controller.selectedTab == .links && !controller.readingForTest
                    && controller.listedForTest.contains { $0.link?.url.absoluteString == first }
            }
            let foundMessage = controller.listedForTest.first { $0.link?.url.absoluteString == first }?.message
            let message = try XCTUnwrap(foundMessage)
            let editedBoth = await model.edit(message, text: "Map \(first) and \(second)", mentions: [], in: chat)
            XCTAssertTrue(editedBoth)
            try await until(controller, "both addresses are listed", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.readingForTest && controller.listedForTest.filter { $0.message == message && $0.link != nil }.count == 2
            }
            let sharedItem = controller.listedForTest.first { $0.link?.url.absoluteString == first }
            let shared = try XCTUnwrap(sharedItem)
            controller.shareForTest(shared.id)
            try await until(controller, "Share opens (\(controller.shareOutcomeForTest))") { controller.presentedViewController is ShareStandIn }
            XCTAssertEqual((controller.presentedViewController as? ShareStandIn)?.item as? URL, URL(string: first))
            let editedSecond = await model.edit(message, text: "Map \(second)", mentions: [], in: chat)
            XCTAssertTrue(editedSecond)
            try await until(controller, "Share closes with its address") { controller.presentedViewController == nil }
            let hasSecondAddress = controller.listedForTest.contains { $0.message == message && $0.link?.url.absoluteString == second }
            XCTAssertTrue(hasSecondAddress, "the message stays, with its other address")
            let stillHasShared = controller.listedForTest.contains { $0.id == shared.id }
            XCTAssertFalse(stillHasShared)
        }
    }

    /// The viewer's Save asks the gallery's gate, as the menu's Save does: held while the photo
    /// is read, then let through, or refused once its message is gone (review code-11).
    func testTheViewersSaveAsksTheGalleryGate() async throws {
        for itemGoes in [false, true] {
            try await runTheViewersSaveAsksTheGalleryGate(itemGoes)
        }
    }

    private func runTheViewersSaveAsksTheGalleryGate(_ itemGoes: Bool) async throws {
        let model = MessagesFixtureModel(.hidden)
        let chat = MessagesFixtureModel.MediaConversation.ivy
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            defer { model.holdsGalleryReads = false }
            let readyItem = controller.listedForTest.first { $0.media?.state == .ready && $0.media?.file != nil }
            let item = try XCTUnwrap(readyItem)
            let otherItem = controller.listedForTest.first { $0.message != item.message }
            let other = try XCTUnwrap(otherItem)
            controller.tapForTest(item.id)
            try await until(controller, "the viewer opens") {
                controller.presentedViewController is MediaViewerController && !controller.leaseForTest.presenting
            }
            let viewer = try XCTUnwrap(controller.presentedViewController as? MediaViewerController)
            try requireTrue(viewer.view.window != nil, "the viewer is on screen")
            model.holdsGalleryReads = true
            if itemGoes { model.unsend(item.message, in: chat) } else { model.setGalleryPinned(true, item: other, in: chat) }
            XCTAssertTrue(controller.changeUnreadForTest)
            var answer: Bool?
            let asking = Task { @MainActor in answer = await viewer.saveAllowedForTest() }
            try await until(controller, "Save's permission is held at the gate") { controller.heldForTest == 1 }
            XCTAssertNil(answer)
            model.holdsGalleryReads = false
            try await bounded("Save's permission is answered") { done in
                Task { @MainActor in
                    await asking.value
                    done()
                }
            }
            XCTAssertEqual(answer, !itemGoes)
        }
    }

    /// The chat going while Info shows it (deleted here or on another phone) ends everything at
    /// once (lead, independent review 7): what is open over Info closes, every link picture
    /// decode stops, an action held at the gate is refused, the list empties, and nothing more
    /// is read or told to the visit.
    func testAChatThatGoesEndsEverythingInInfo() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            defer {
                model.holdsGalleryReads = false
                controller.holdsLinkDecodesForTest = false
            }
            controller.holdsLinkDecodesForTest = true
            controller.pickForTest(.links)
            try await until(controller, "the links are listed", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                controller.listedForTest.contains { $0.link != nil } && !controller.readingForTest
            }
            try await showPicturedLinks(controller)
            // Not one of Trail Crew's pins: the held Pin must be what would pin it.
            let visibleLink = controller.listedForTest.first { $0.link != nil && !$0.isPinned && controller.cellForTest($0.id) != nil }
            let link = try XCTUnwrap(visibleLink)
            try requireTrue(model.galleryPins[chat]?.contains(link.id) != true)
            controller.shareForTest(link.id)
            try await until(controller, "Share opens (\(controller.shareOutcomeForTest))") { controller.presentedViewController is ShareStandIn }
            // A read again held, and an action waiting at the gate for it.
            model.holdsGalleryReads = true
            let otherLink = controller.listedForTest.first { $0.id != link.id }
            let other = try XCTUnwrap(otherLink)
            model.setGalleryPinned(true, item: other, in: chat)
            let gateReads = controller.gateReadsEndedForTest
            try await bounded("the held Pin's item read is under way") { done in
                model.itemReadHeld = done
                controller.pinForTest(link.id, true)
            }
            model.itemReadHeld = nil
            XCTAssertEqual(controller.heldForTest, 1)
            let itemReads = model.galleryItemReads
            let noted = host.noted.count

            model.delete(chat)
            try await until(controller, "Info ends everything") {
                controller.closedForTest && controller.presentedViewController == nil && controller.heldForTest == 0
            }
            XCTAssertEqual(controller.linkDecodes, 0, "no decode left")
            XCTAssertTrue(controller.listedForTest.isEmpty, "the list is empty")
            XCTAssertEqual(controller.pageReadsForTest, 0, "no page on its way")
            let pinRefused = controller.gateTraceForTest.last.map { $0.id == link.id && !$0.ran } == true
            XCTAssertTrue(pinRefused, "the held Pin is refused")
            XCTAssertNotEqual(model.galleryPins[chat]?.contains(link.id), true)
            XCTAssertTrue(host.noted.isEmpty && noted > 0, "the visit is told the gallery holds nothing")
            // The held decodes and reads let go find nothing to keep.
            let started = controller.linkDecodesStartedForTest
            controller.holdsLinkDecodesForTest = false
            model.holdsGalleryReads = false
            try await until(controller, "every decode came to its end") { controller.linkDecodesEndedForTest == started }
            XCTAssertFalse(controller.hasLinkPictureForTest(link))
            XCTAssertTrue(controller.listedForTest.isEmpty, "a read that lands after is dropped")
            // The refused Pin's read, let go into a changed model, reads nothing more (review code-13).
            try await until(controller, "the held Pin's read ends") { controller.gateReadsEndedForTest > gateReads }
            XCTAssertEqual(model.galleryItemReads, itemReads, "no read after the chat went")
        }
    }

    /// When UIKit refuses to present Share (`lease.open` returns false), `shareOutcomeForTest`
    /// never claims "presented" and the lease holds nothing and is not presenting.
    func testAShareUIKitRefusesIsNotReportedAsOpen() async throws {
        let model = MessagesFixtureModel(.hidden)
        let chat = MessagesFixtureModel.MediaConversation.ivy
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, window in
            controller.view.layoutIfNeeded()
            controller.collectionView.layoutIfNeeded()
            let visibleReadyItem = controller.listedForTest.first {
                $0.media?.state == .ready && $0.media?.file != nil && controller.cellForTest($0.id) != nil
            }
            let item = try XCTUnwrap(visibleReadyItem)
            // Detach Info from the window (not a dismissal, so Info stays open and its cell stays
            // loaded): `lease.canOpen` is true, and UIKit refuses `host.present(...)` cleanly.
            window.rootViewController = nil
            try requireTrue(!controller.closedForTest && controller.view.window == nil && controller.cellForTest(item.id) != nil)
            controller.shareForTest(item.id)
            XCTAssertNotEqual(controller.shareOutcomeForTest, "presented")
            XCTAssertEqual(controller.shareOutcomeForTest, "refused by UIKit")
            XCTAssertNil(controller.presentedViewController)
            XCTAssertTrue(controller.leaseForTest.holds == nil && !controller.leaseForTest.isOpen && !controller.leaseForTest.presenting)
        }
    }

    /// Switching tabs closes what was open from the tab leaving, so nothing stays open without its
    /// tab monitoring covers or unsends.
    func testSwitchingTabsClosesWhatWasOpenForTheOldTab() async throws {
        let model = MessagesFixtureModel(.hidden)
        let chat = MessagesFixtureModel.MediaConversation.ivy
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            let readyPhoto = controller.listedForTest.first { $0.media?.state == .ready && $0.media?.file != nil }
            let photo = try XCTUnwrap(readyPhoto)
            controller.shareForTest(photo.id)
            try await until(controller, "Share opens (\(controller.shareOutcomeForTest))") {
                controller.presentedViewController is ShareStandIn && !controller.leaseForTest.presenting
            }
            controller.pickForTest(.files)
            XCTAssertNil(controller.leaseForTest.holds, "the lease lets go in the same turn")
            try await until(controller, "Share closes when switching tabs") { controller.presentedViewController == nil }
        }
    }

    /// A covered photo closes the viewer and signals completion even when the viewer has its own
    /// sheet presented over it (one dismissal from Info closes the whole chain).
    func testACoveredViewerWithAChildSheetStillClosesAndSignals() async throws {
        let model = MessagesFixtureModel(.hidden)
        let chat = MessagesFixtureModel.MediaConversation.ivy
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            let readyPhoto = controller.listedForTest.first { $0.media?.state == .ready && $0.media?.file != nil }
            let photo = try XCTUnwrap(readyPhoto)
            controller.tapForTest(photo.id)
            try await until(controller, "the viewer opens") {
                controller.presentedViewController is MediaViewerController && !controller.leaseForTest.presenting
            }
            let viewer = try XCTUnwrap(controller.presentedViewController as? MediaViewerController)
            let child = UIViewController()
            try await presentOver(viewer, child)
            try requireTrue(viewer.presentedViewController === child)
            host.covered = [photo.message]
            host.changed?()
            XCTAssertTrue(viewer.view.alpha == 0 && child.view.alpha == 0, "whole chain hidden in the cover's turn")
            try await until(controller, "the viewer and its child close") { controller.presentedViewController == nil }
        }
    }

    /// A newer page plan applying while a superseded pin move still holds `pinMoving` leaves a
    /// ready held tap queued in `openWhenHere`; when the discarded pin move clears `pinMoving`
    /// without another apply, the deferred open is retried and opens the viewer, while the
    /// discarded pin move counts as discarded (never applied, no CPU sample) (review round 2, 3.6–3.7).
    func testAHeldTapDuringASupersededPinMoveStillOpensTheViewer() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            defer { controller.holdsPinMovePlanForTest = false }
            try requireTrue(!controller.tabAtEndForTest)
            let pinCandidate = controller.listedForTest.first {
                !$0.isPinned && $0.media?.state == .ready && controller.cellForTest($0.id) == nil
            } ?? controller.listedForTest.first { !$0.isPinned }
            let pinTarget = try XCTUnwrap(pinCandidate)
            let tapCandidate = controller.listedForTest.first {
                $0.id != pinTarget.id && $0.media?.kind == .photo && $0.media?.state == .ready && $0.media?.file != nil
            }
            let tapTarget = try XCTUnwrap(tapCandidate)

            // Start a pin move and hold its off-main plan before it applies (keeping `pinMoving` true).
            controller.holdsPinMovePlanForTest = true
            controller.pinForTest(pinTarget.id, true)
            try await until(controller, "pin move plan is held while pinMoving is true") {
                controller.pinMovePlanHeldForTest == 1 && !controller.refreshingForTest
            }

            // Supersede the held pin plan with a page 2 plan and tap a ready photo while held.
            let countBefore = controller.listedForTest.count
            let list = controller.collectionView!
            controller.view.layoutIfNeeded()
            list.layoutIfNeeded()
            list.contentOffset.y = max(0, list.contentSize.height - list.bounds.height)
            list.layoutIfNeeded()
            controller.tapForTest(tapTarget.id)
            try await until(controller, "page 2 applied while superseded pin move still holds pinMoving", each: {
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
                if controller.listedForTest.count == countBefore && controller.pageReadsForTest == 0 {
                    list.contentOffset.y = max(0, list.contentSize.height - list.bounds.height)
                    list.layoutIfNeeded()
                }
            }) {
                controller.listedForTest.count > countBefore
                    && !controller.refreshingForTest
                    && controller.pageReadsForTest == 0
                    && !controller.listedForTest.contains { $0.media?.state == .loading }
                    && controller.heldForTest == 0
                    && controller.openWhenHereForTest == tapTarget.id
                    && controller.viewerForTest == nil
            }

            // Release the superseded pin move: it discards without an apply, clears `pinMoving`, and
            // retries the deferred open so the viewer opens.
            controller.holdsPinMovePlanForTest = false
            try await until(controller, "deferred tap opens the viewer when discarded pin move releases pinMoving") {
                controller.viewerForTest != nil && !controller.leaseForTest.presenting && !controller.readingForTest
            }
            XCTAssertNil(controller.openWhenHereForTest)
            XCTAssertEqual(controller.pinMovesDiscardedForTest, 1, "superseded pin move counted as discarded")
            XCTAssertEqual(controller.pinMovesAppliedForTest, 0, "discarded pin move not counted as applied")
            XCTAssertTrue(controller.pinMoveCPUForTest.isEmpty, "discarded pin move recorded no CPU sample")
            let viewer = try XCTUnwrap(controller.viewerForTest)
            try await bounded("viewer closes") { done in
                viewer.dismiss(animated: false) { done() }
            }
        }
    }

    /// A held action's wall and CPU measurements (and signpost interval) stop after `action.act`
    /// and `action.refused` finish executing, never before (review round 2, 3.8).
    func testHeldActionCPUTimingIncludesActionExecution() async throws {
        let model = MessagesFixtureModel(.hidden)
        let chat = MessagesFixtureModel.MediaConversation.ivy
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            defer { model.holdsGalleryReads = false }
            controller.view.layoutIfNeeded()
            controller.collectionView.layoutIfNeeded()
            let visibleReady = controller.listedForTest.first {
                $0.media?.state == .ready && $0.media?.file != nil && controller.cellForTest($0.id) != nil
            }
            let item = try XCTUnwrap(visibleReady)
            let otherCandidate = controller.listedForTest.first { $0.id != item.id && !$0.isPinned }
            let other = try XCTUnwrap(otherCandidate)

            let spin = Duration.milliseconds(4)
            let holdsBefore = controller.holdsForTest.count
            let holdsCPUBefore = controller.holdsCPUForTest.count
            var holdsDuringAct: Int?
            var holdsCPUDuringAct: Int?
            controller.shareSheetForTest = { shared in
                holdsDuringAct = controller.holdsForTest.count
                holdsCPUDuringAct = controller.holdsCPUForTest.count
                let startCPU = ChatInfoViewController.threadCPU()
                while ChatInfoViewController.threadCPU() - startCPU < spin {}
                return ShareStandIn(item: shared)
            }
            model.holdsGalleryReads = true
            model.setGalleryPinned(true, item: other, in: chat)
            XCTAssertTrue(controller.readingForTest)
            controller.shareForTest(item.id)
            XCTAssertEqual(controller.heldForTest, 1)
            model.holdsGalleryReads = false
            try await until(controller, "held Share finishes and records CPU after action.act") {
                controller.heldForTest == 0
                    && controller.holdsCPUForTest.count > holdsCPUBefore
                    && controller.presentedViewController is ShareStandIn
                    && !controller.leaseForTest.presenting
            }
            XCTAssertEqual(holdsDuringAct, holdsBefore, "hold wall timing stopped after action.act, not before")
            XCTAssertEqual(holdsCPUDuringAct, holdsCPUBefore, "hold CPU timing stopped after action.act, not before")
            XCTAssertEqual(controller.holdsForTest.count, holdsBefore + 1)
            XCTAssertEqual(controller.holdsCPUForTest.count, holdsCPUBefore + 1)
            let actCPU = try XCTUnwrap(controller.holdsCPUForTest.last)
            XCTAssertGreaterThanOrEqual(actCPU, spin, "recorded hold CPU \(actCPU) includes action.act's \(spin) work")
            if let presented = controller.presentedViewController {
                await settleTransitions(from: controller)
                try await bounded("share sheet closes") { done in
                    presented.dismiss(animated: false) { done() }
                }
            }
            try await until(controller, "pin refresh settles") { !controller.readingForTest }

            // Refused branch: `action.refused` work is also included in the hold's CPU timing.
            let refusedBefore = controller.holdsCPUForTest.count
            var holdsCPUDuringRefused: Int?
            var saveResult: Bool?
            model.holdsGalleryReads = true
            model.setGalleryPinned(false, item: other, in: chat)
            host.covered = [item.message]
            controller.saveForTest(item.id) { ok in
                saveResult = ok
                holdsCPUDuringRefused = controller.holdsCPUForTest.count
                let startCPU = ChatInfoViewController.threadCPU()
                while ChatInfoViewController.threadCPU() - startCPU < spin {}
            }
            XCTAssertEqual(controller.heldForTest, 1)
            model.holdsGalleryReads = false
            try await until(controller, "refused Save finishes and records CPU after action.refused") {
                saveResult == false && controller.heldForTest == 0 && controller.holdsCPUForTest.count > refusedBefore
            }
            XCTAssertEqual(holdsCPUDuringRefused, refusedBefore, "hold CPU timing stopped after action.refused, not before")
            let refusedCPU = try XCTUnwrap(controller.holdsCPUForTest.last)
            XCTAssertGreaterThanOrEqual(refusedCPU, spin, "recorded refused hold CPU \(refusedCPU) includes action.refused's \(spin) work")
        }
    }

    /// A held media tap waiting on a pin move's landing presents `MediaViewerController` after
    /// `dataSource.apply` has committed the move and outside `movePinned`'s `Motion` animation block.
    func testAHeldMediaTapDuringAPinMovePresentsViewerAfterSnapshotApplyOutsideAnimation() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        try await withOpenInfo(model, chat, host: host) { controller, _ in
            defer { controller.holdsPinMovePlanForTest = false }
            try await until(controller, "initial gallery settles", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.readingForTest && controller.pageReadsForTest == 0
                    && !controller.listedForTest.contains { $0.media?.state == .loading }
            }
            let pinCandidate = controller.listedForTest.first {
                !$0.isPinned && $0.media?.state == .ready && controller.cellForTest($0.id) != nil
            }
            let pinItem = try XCTUnwrap(pinCandidate)
            let tapCandidate = controller.listedForTest.first {
                $0.id != pinItem.id && $0.media?.kind == .photo && $0.media?.state == .ready && $0.media?.file != nil
            }
            let tapTarget = try XCTUnwrap(tapCandidate)

            var sawPresent = false
            var presentInsideAnimation = true
            var snapshotHadPinAtPresent = false
            controller.onViewerPresentForTest = { [weak controller] insideAnimation in
                sawPresent = true
                presentInsideAnimation = insideAnimation
                snapshotHadPinAtPresent = controller.flatMap { controller in
                    controller.galleryIDs.existingID(for: pinItem.id).map {
                        controller.itemIdentifiersForTest(in: .pinned(.media)).contains(.gallery($0))
                    }
                } == true
            }

            let movesBefore = controller.pinMovesAppliedForTest
            let passesBefore = controller.wholeListPassesForTest
            controller.holdsPinMovePlanForTest = true
            controller.pinForTest(pinItem.id, true)
            XCTAssertTrue(controller.readingForTest)
            controller.tapForTest(tapTarget.id)
            try await until(controller, "pin move plan is held with deferred tap queued", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                controller.pinMovePlanHeldForTest == 1
                    && controller.heldForTest == 0
                    && controller.openWhenHereForTest == tapTarget.id
            }

            controller.holdsPinMovePlanForTest = false
            try await until(controller, "held tap opens viewer after pin move applies", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                controller.viewerForTest != nil
                    && !controller.leaseForTest.presenting
                    && !controller.readingForTest
                    && controller.pinMovesAppliedForTest > movesBefore
            }

            XCTAssertTrue(sawPresent, "viewer opened through openViewer")
            XCTAssertFalse(presentInsideAnimation, "viewer presentation never runs inside an active UIView animation block")
            XCTAssertTrue(snapshotHadPinAtPresent, "dataSource snapshot already applied the pin move before presenting the viewer")
            XCTAssertEqual(controller.wholeListPassesForTest, passesBefore)
            let deferredOpenLag = try XCTUnwrap(controller.deferredOpenLagForTest, "deferred viewer open ran on the next main turn")
            XCTAssertLessThanOrEqual(deferredOpenLag, Duration.milliseconds(17), "deferred viewer open lag \(deferredOpenLag) stays within one frame")
        }
    }

    /// A visit: Hide Media covers what carries media and marked messages, until Show All.
    @MainActor private final class StubHost: ChatGalleryHost {
        struct NoteCall {
            var changed: [ChatGalleryCoverQuery]
            var removed: Set<UUID>
            var full: Bool
        }
        var hidesMedia = true
        var shown: Set<UUID> = []
        /// What Show All was given (the gallery's covered items at the tap).
        var shownByShowAll: Set<UUID> = []
        /// Messages covered whatever they carry (a Hide from another phone).
        var covered: Set<UUID> = []
        /// Optional real `HiddenVisit` backing this stub (mirrors `ChatGalleryBridge` +
        /// `ConversationViewController.noteGalleryItems` when set).
        var visit: HiddenVisit?
        private var galleryHidden: [UUID: (marked: Bool, byChat: Bool)] = [:]
        var changed: (@MainActor () -> Void)?
        /// The chat's own rule: `covered` as the visit's marks (a Hide), never shown.
        func galleryCoverRule() -> HiddenCoverRule {
            if let visit { return visit.coverRule(hidesMedia: hidesMedia) }
            return HiddenCoverRule(
                marks: Dictionary(uniqueKeysWithValues: covered.map { ($0, true) }), shown: shown.union(shownByShowAll).subtracting(covered),
                hidesMedia: hidesMedia
            )
        }
        func galleryShowAll(_ loaded: Set<UUID>) {
            shownByShowAll.formUnion(loaded)
            if var current = visit {
                current.confirm()
                let others = galleryHidden.filter { loaded.contains($0.key) && !current.shown.contains($0.key) }
                if !others.isEmpty { current.showElsewhere(others) }
                visit = current
            }
            changed?()
        }
        func galleryObserveVisit(_ changed: @escaping @MainActor () -> Void) { self.changed = changed }
        private var notedByID: [UUID: ChatGalleryCoverQuery] = [:]
        var noted: [ChatGalleryCoverQuery] { Array(notedByID.values) }
        /// Every `galleryNote` / `galleryNoteChanges` call received, in delivery order.
        var noteLog: [NoteCall] = []
        func galleryNote(_ items: [ChatGalleryCoverQuery]) {
            let previousIDs = Set(notedByID.keys)
            notedByID = Dictionary(uniqueKeysWithValues: items.map { ($0.message, $0) })
            noteLog.append(NoteCall(changed: items, removed: previousIDs.subtracting(notedByID.keys), full: true))
            if var current = visit {
                galleryHidden = [:]
                for item in items where item.isMarked || (hidesMedia && item.carriesMedia) {
                    galleryHidden[item.message] = (marked: item.isMarked, byChat: hidesMedia && item.carriesMedia)
                }
                _ = current.noteElsewhere(items.map { ($0.message, $0.isMarked, hidesMedia && $0.carriesMedia) })
                visit = current
            }
        }
        func galleryNoteChanges(_ changed: [ChatGalleryCoverQuery], removed: Set<UUID>, hidesMedia notedHides: Bool) {
            // The note's own Hide Media, as the chat's bridge applies it.
            let hidesMedia = notedHides
            for id in removed {
                notedByID.removeValue(forKey: id)
                galleryHidden.removeValue(forKey: id)
            }
            for item in changed {
                notedByID[item.message] = item
                let byChat = hidesMedia && item.carriesMedia
                if item.isMarked || byChat {
                    galleryHidden[item.message] = (marked: item.isMarked, byChat: byChat)
                } else {
                    galleryHidden.removeValue(forKey: item.message)
                }
            }
            noteLog.append(NoteCall(changed: changed, removed: removed, full: false))
            if var current = visit {
                _ = current.noteElsewhereChanges(
                    changed: changed.map { ($0.message, $0.isMarked, hidesMedia && $0.carriesMedia) },
                    removed: removed
                )
                visit = current
            }
        }
        /// The visit's filter, as the chat's bridge gives it; nil tells every item.
        var noteFilter: ChatGalleryNoteFilter?
        func galleryNoteFilter() -> ChatGalleryNoteFilter? {
            if let noteFilter { return noteFilter }
            if let visit {
                return ChatGalleryNoteFilter(
                    hidesMedia: hidesMedia, known: [],
                    marks: visit.marks, granted: visit.grantedElsewhere, marked: visit.markedElsewhere, media: visit.mediaElsewhere
                )
            }
            return nil
        }
        func galleryShowInChat(_ item: ChatGalleryCoverQuery) {}
        var openerTakenCount = 0
        var openedViaOpenerLinks: [URL] = []
        var openedViaOpenerPosts: [MessagesPost] = []
        func galleryTakeOpener() -> MessagesLateOpener {
            openerTakenCount += 1
            return MessagesLateOpener(
                openLink: { [weak self] url in self?.openedViaOpenerLinks.append(url) },
                openPost: { [weak self] post in self?.openedViaOpenerPosts.append(post) }
            )
        }
        /// The last link opened, with the opener captured at the tap and its check that the item is still there.
        var opened: (link: ChatGalleryLink, opener: MessagesLateOpener, stillThere: @MainActor () async -> Bool)?
        func galleryOpen(
            _ link: ChatGalleryLink, item: ChatGalleryCoverQuery, opener: MessagesLateOpener,
            stillThere: @escaping @MainActor () async -> Bool
        ) {
            opened = (link, opener, stillThere)
        }
    }
}
