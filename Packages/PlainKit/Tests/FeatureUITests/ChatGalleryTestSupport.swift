import BrowserCore
import Foundation
import Testing
@testable import FeatureUI
#if os(iOS)
import QuartzCore
import UIKit
#endif

/// Shared test helpers for `ChatGalleryTests` and `ChatGalleryCostTests`.
protocol ChatGalleryTestSupport: Sendable {}

#if os(iOS)
enum ChatGalleryTestSupportTypes {
    /// A small seeded generator: the random states are the same on every run.
    nonisolated struct SplitMix: RandomNumberGenerator {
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

    struct TimedOut: Error { let what: String }

    /// A visit: Hide Media covers what carries media and marked messages, until Show All.
    @MainActor final class StubHost: ChatGalleryHost {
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
        /// The Hide Media each `galleryNoteChanges` carried, in delivery order.
        var notedHidesMedia: [Bool] = []
        func galleryNoteChanges(_ changed: [ChatGalleryCoverQuery], removed: Set<UUID>, hidesMedia notedHides: Bool) {
            notedHidesMedia.append(notedHides)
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

extension ChatGalleryTestSupport {
    typealias SplitMix = ChatGalleryTestSupportTypes.SplitMix
    typealias TimedOut = ChatGalleryTestSupportTypes.TimedOut
    typealias StubHost = ChatGalleryTestSupportTypes.StubHost

    /// Waits until `condition` holds, checked at each change Info reports (`changesForTest`: an
    /// apply, a tab's data, a close): a wait for the event, never for time. `seconds` only guards
    /// against a hang. `each` runs at every change first (a layout, so cells come and go).
    @MainActor func until(
        _ controller: ChatInfoViewController, _ what: @autoclosure () -> String, seconds: Double = 30,
        recordFailure: Bool = true, each: () -> Void = {}, _ condition: () -> Bool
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
        if recordFailure { Issue.record("timed out: \(message)") }
        throw TimedOut(what: message)
    }

    @MainActor func untilEachTurn(
        _ what: @autoclosure () -> String, seconds: Double = 10, _ condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !condition() {
            if ContinuousClock.now >= deadline {
                let message = what()
                Issue.record("timed out: \(message)")
                throw TimedOut(what: message)
            }
            await nextMainTurn()
        }
    }

    @MainActor func nextMainTurn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @MainActor func waitDisplayFrames(_ count: Int) async {
        await DisplayFrameWaiter().wait(count)
    }

    @MainActor func tearDownWindow(_ window: UIWindow) async {
        window.isHidden = true
        window.rootViewController = nil
        CATransaction.flush()
        await nextMainTurn()
    }

    /// Mounts `root` in a window without presenting any view controller, flushes its initial
    /// layout turn before running `body`, and always tears down the window before returning.
    @MainActor func withWindow(
        frame: CGRect = CGRect(x: 0, y: 0, width: 402, height: 874),
        root: UIViewController,
        _ body: @MainActor (UIWindow) async throws -> Void
    ) async throws {
        let window = UIWindow(frame: frame)
        window.rootViewController = root
        window.isHidden = false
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

    /// Embeds `child` inside `parent` (`addChild` + view in hierarchy + `didMove`) without
    /// presenting.
    @MainActor func embedChild(_ child: UIViewController, in parent: UIViewController) {
        parent.addChild(child)
        child.view.frame = parent.view.bounds
        child.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        parent.view.addSubview(child.view)
        child.didMove(toParent: parent)
        CATransaction.flush()
        child.view.layoutIfNeeded()
    }

    @MainActor func removeChild(_ child: UIViewController) {
        child.willMove(toParent: nil)
        child.view.removeFromSuperview()
        child.removeFromParent()
    }

    /// Info embedded as a child of a plain container root view controller (never presented), its
    /// first page read and listed.
    @MainActor func withEmbeddedInfo(
        _ model: MessagesFixtureModel,
        _ chat: UUID,
        host: StubHost,
        now: (@MainActor () -> Date)? = nil,
        _ body: @MainActor (ChatInfoViewController, UIWindow) async throws -> Void
    ) async throws {
        await model.picturesWritten()
        let container = UIViewController()
        let controller = ChatInfoViewController(state: ChatInfoState(model: model, conversation: chat), host: host, onFold: nil)
        controller.nowForTest = now
        try await withWindow(root: container) { window in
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
            try await body(controller, window)
        }
    }

    @MainActor func formatMs(_ duration: Duration?) -> String {
        let (seconds, attoseconds) = (duration ?? .zero).components
        return String(format: "%.3f", Double(seconds) * 1_000.0 + Double(attoseconds) / 1e15)
    }

    @MainActor func printLandingPhases(_ controller: ChatInfoViewController, from start: Int) {
        func line(_ prefix: String, kind: String, total: Duration, phases: [String: Duration]) -> String {
            "\(prefix) kind=\(kind) total=\(formatMs(total)) steps=\(formatMs(phases["steps"])) apply=\(formatMs(phases["apply"])) layout=\(formatMs(phases["layout"])) redraw=\(formatMs(phases["redraw"])) notes=\(formatMs(phases["notes"])) cover=\(formatMs(phases["cover"])) lease=\(formatMs(phases["lease"])) deferred=\(formatMs(phases["deferred"]))"
        }
        let phasesList = Array(controller.landingPhasesForTest.dropFirst(start))
        let details = Array(controller.landingDetailsForTest.dropFirst(start))
        let entries = Array(zip(details, phasesList))
        for (detail, phases) in entries {
            print(line("LANDING-PHASES", kind: detail.kind, total: detail.total, phases: phases))
        }
        if let worst = entries.max(by: { $0.0.total < $1.0.total }) {
            print(line("LANDING-PHASES-WORST", kind: worst.0.kind, total: worst.0.total, phases: worst.1))
        }
    }

    @MainActor func printViewerPhasesLine(_ prefix: String, phases: [String: Duration], present: Duration) {
        let preLease = phases["preLease"] ?? .zero
        let initCPU = phases["init"] ?? .zero
        let viewDidLoad = phases["viewDidLoad"] ?? .zero
        let viewWillAppear = phases["viewWillAppear"] ?? .zero
        let layout = phases["viewDidLayoutSubviews"] ?? .zero
        let cell = phases["cellForItemAt"] ?? .zero
        let own = preLease + initCPU + viewDidLoad + viewWillAppear + layout + cell
        print("\(prefix) own=\(formatMs(own)) preLease=\(formatMs(preLease)) init=\(formatMs(initCPU)) viewDidLoad=\(formatMs(viewDidLoad)) viewWillAppear=\(formatMs(viewWillAppear)) layout=\(formatMs(layout)) cell=\(formatMs(cell)) present=\(formatMs(present))")
    }

    @MainActor func printViewerPhases(_ controller: ChatInfoViewController, from start: Int = 0) {
        let phasesList = Array(controller.deferredOpenPhasesForTest.dropFirst(start))
        let presentsList = Array(controller.deferredOpenPresentsForTest.dropFirst(start))
        for (index, phases) in phasesList.enumerated() {
            let present = presentsList.indices.contains(index) ? presentsList[index] : .zero
            printViewerPhasesLine("VIEWER-PHASES", phases: phases, present: present)
        }
    }
}

@MainActor
private final class DisplayFrameWaiter: NSObject {
    private var link: CADisplayLink?
    private var continuation: CheckedContinuation<Void, Never>?
    private var remainingFrames = 0

    func wait(_ count: Int) async {
        guard count > 0 else { return }
        remainingFrames = count
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            let displayLink = CADisplayLink(target: self, selector: #selector(handleDisplayLink(_:)))
            self.link = displayLink
            displayLink.add(to: .main, forMode: .common)
        }
    }

    @objc private func handleDisplayLink(_ sender: CADisplayLink) {
        guard continuation != nil else { return }
        remainingFrames -= 1
        guard remainingFrames <= 0 else { return }
        let continuation = self.continuation
        self.link?.invalidate()
        self.link = nil
        self.continuation = nil
        continuation?.resume()
    }
}
#endif
