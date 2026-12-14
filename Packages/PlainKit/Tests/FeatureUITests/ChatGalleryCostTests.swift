import BrowserCore
import Foundation
import Testing
@testable import FeatureUI
#if os(iOS)
import UIKit
#endif

/// Main-thread CPU cost tests for a chat's gallery in Info, isolated in a `CostTests` suite so
/// other suites' load cannot skew CPU measurements.
@MainActor @Suite(.serialized) struct ChatGalleryCostTests: ChatGalleryTestSupport {
    #if os(iOS)
    /// A tap during a read again never feels slow, and no landing or pin move holds a scroll frame
    /// (lead): with 2,400+ of Trail Crew's photos and videos loaded, pins and unpins go through
    /// `pinForTest` (the menu's path, driving `pinMotion` and `movePinned` through animation
    /// application and layout), covering a page that brings an older month, a last unpin, a first
    /// pin (pinned section empty before), a held media tap that opens the viewer during a landing,
    /// a new month landing after midnight across a clock change, an unsend that empties a month,
    /// and random pin, unpin and download rounds. Through every round no pass over the whole list
    /// runs on the main thread, and the worst hold and worst landing main-thread CPU (pin moves
    /// included) stay under 8.3 ms.
    @MainActor @Test(arguments: [7, 8] as [UInt64])
    func aHeldTapAndAReadAgainStayUnderAFrameOnTheLargeGallery(_ seed: UInt64) async throws {
        var random = SplitMix(seed: seed &* 0x2545_f491)
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        await model.picturesWritten()
        // One own photo in its own month (January 2027, newer than Trail Crew's 18 months):
        // already loaded before the rounds so unsending it empties an existing month section, and
        // advancing the clock into February 2027 inserts a brand-new month before January 2027.
        let soloFile = try #require(model.galleryPhotoFiles.first)
        let soloDate = try #require(Calendar.current.date(from: DateComponents(year: 2027, month: 1, day: 15, hour: 12)))
        var clockNow = try #require(Calendar.current.date(from: DateComponents(year: 2027, month: 1, day: 31, hour: 23, minute: 59)))
        let soloMessageID = UUID()
        let soloMedia = ChatMedia(id: "\(soloMessageID.uuidString)/0", index: 0, kind: .photo, aspect: 1, file: soloFile, state: .ready)
        var history = model.messages(in: chat)
        var soloMessage = ChatMessage(
            id: soloMessageID, sender: model.me, isOwn: true, text: "", date: soloDate, canUnsend: true
        )
        soloMessage.media = [soloMedia]
        history.append(soloMessage)
        model.replaceHistory(history, in: chat)

        try await withEmbeddedInfo(model, chat, host: host, now: { clockNow }) { controller, _ in
            controller.measuresLayoutForTest = true

            // Load most pages (~2,040+ items), leaving the tail pages so the first measured round
            // brings a brand-new older month onto an already-large gallery.
            var pages = 0
            while controller.listedForTest.count < 2_040 && !controller.tabAtEndForTest {
                let before = controller.listedForTest.count
                let list = controller.collectionView!
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
                list.contentOffset.y = max(0, list.contentSize.height - list.bounds.height)
                list.layoutIfNeeded()
                try await until(controller, "the next page joins", each: {
                    controller.view.layoutIfNeeded()
                    list.layoutIfNeeded()
                }) {
                    controller.listedForTest.count > before || controller.tabAtEndForTest
                }
                pages += 1
                try #require(pages <= 40, "no more pages than the tab has")
            }
            try #require(!controller.tabAtEndForTest, "at least one older-month page remains")
            controller.collectionView.contentOffset.y = 0
            controller.view.layoutIfNeeded()
            controller.collectionView.layoutIfNeeded()
            try await until(controller, "setup settles before measured rounds", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.readingForTest && controller.pageReadsForTest == 0
                    && !controller.listedForTest.contains { $0.media?.state == .loading }
            }

            let passesStart = controller.wholeListPassesForTest
            let appliesStart = controller.readAgainAppliesForTest.count
            let holdsStart = controller.holdsForTest.count
            let listAppliesStart = controller.listAppliesForTest.count

            // Structural round 1: a page that brings an older month onto the large gallery.
            let monthsBefore = Set(controller.listedForTest.map { ChatGalleryRules.month(of: $0.date) })
            while !controller.tabAtEndForTest {
                let before = controller.listedForTest.count
                let list = controller.collectionView!
                controller.view.layoutIfNeeded()
                list.layoutIfNeeded()
                list.contentOffset.y = max(0, list.contentSize.height - list.bounds.height)
                list.layoutIfNeeded()
                try await until(controller, "older-month page joins", each: {
                    controller.view.layoutIfNeeded()
                    list.layoutIfNeeded()
                }) {
                    controller.listedForTest.count > before || controller.tabAtEndForTest
                }
                pages += 1
                try #require(pages <= 40, "no more pages than the tab has")
            }
            try await until(controller, "older-month page settles", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.readingForTest && controller.pageReadsForTest == 0
                    && !controller.listedForTest.contains { $0.media?.state == .loading }
            }
            let monthsAfter = Set(controller.listedForTest.map { ChatGalleryRules.month(of: $0.date) })
            #expect(monthsAfter.count > monthsBefore.count, "page brought at least one older month")
            #expect(controller.wholeListPassesForTest == passesStart, "older-month page: no whole-list pass on main")

            // Scroll back to the top so pinned items and top tiles are on screen during pin moves,
            // exercising `stepFadeOut` and `Motion.contentSpring` as well as off-screen moves.
            controller.collectionView.contentOffset.y = 0
            controller.view.layoutIfNeeded()
            controller.collectionView.layoutIfNeeded()
            try await until(controller, "top tiles settle", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.readingForTest && !controller.listedForTest.contains { $0.media?.state == .loading }
            }

            let listed = controller.listedForTest
            try #require(listed.count >= 2_400, "the whole gallery listed")
            // Save's targets: photos and videos here to save (review code-12).
            let saveable = listed.filter {
                $0.message != soloMessageID && $0.media?.state == .ready && $0.media?.file != nil
            }.sorted { $0.id < $1.id }
            var remote = listed.filter {
                $0.message != soloMessageID && $0.media?.state == .remote
            }.sorted { $0.id < $1.id }
            let pinnable = listed.filter {
                $0.message != soloMessageID && !$0.isPinned && $0.media?.state != .unavailable
            }.sorted { $0.id < $1.id }
            try #require(saveable.count >= 12 && pinnable.count >= 12)

            // Structural round 2: unpin every pinned item through `pinForTest`, ending with the last unpin.
            let initialPins = listed.filter(\.isPinned).sorted { $0.id < $1.id }
            try #require(!initialPins.isEmpty)
            for item in initialPins {
                let movesBefore = controller.pinMovesAppliedForTest
                let passes = controller.wholeListPassesForTest
                controller.pinForTest(item.id, false)
                #expect(controller.readingForTest, "unpin \(item.id): read is due")
                try await until(controller, "unpin \(item.id) move applies", each: {
                    controller.view.layoutIfNeeded()
                    controller.collectionView.layoutIfNeeded()
                }) {
                    !controller.readingForTest && controller.pinMovesAppliedForTest > movesBefore
                }
                #expect(controller.wholeListPassesForTest == passes, "unpin \(item.id): no whole-list pass on main")
            }
            let hasNoPinned = !controller.listedForTest.contains(where: \.isPinned)
            #expect(hasNoPinned, "pinned section is empty after last unpin")

            // Structural round 3: first pin (pinned section empty before) through `pinForTest`, with a held Save.
            let firstPin = pinnable.first { controller.cellForTest($0.id) != nil } ?? pinnable[0]
            var pinnedHere = [ChatGalleryItem]()
            do {
                let movesBefore = controller.pinMovesAppliedForTest
                let passes = controller.wholeListPassesForTest
                controller.pinForTest(firstPin.id, true)
                #expect(controller.readingForTest, "first pin: read is due")
                let target = saveable[Int.random(in: 0..<saveable.count, using: &random)].id
                var answer: Bool?
                controller.saveForTest(target) { answer = $0 }
                #expect(controller.heldForTest == 1, "first pin: Save is held")
                try await until(controller, "first pin move applies and Save runs", each: {
                    controller.view.layoutIfNeeded()
                    controller.collectionView.layoutIfNeeded()
                }) {
                    answer != nil && !controller.readingForTest && controller.heldForTest == 0
                        && controller.pinMovesAppliedForTest > movesBefore
                }
                #expect(answer == true)
                let firstPinIsPinned = controller.listedForTest.contains { $0.id == firstPin.id && $0.isPinned }
                #expect(firstPinIsPinned)
                #expect(controller.wholeListPassesForTest == passes, "first pin: no whole-list pass on main")
                pinnedHere.append(firstPin)
            }

            // Structural round 4: held media tap that issues the viewer open during a landing.
            do {
                let pinCandidate = pinnable.first { candidate in
                    !pinnedHere.contains { $0.id == candidate.id } && controller.cellForTest(candidate.id) != nil
                } ?? pinnable.first { candidate in
                    !pinnedHere.contains { $0.id == candidate.id }
                }
                let pinItem = try #require(pinCandidate)
                let tapCandidate = saveable.first { $0.id != pinItem.id }
                let tapTarget = try #require(tapCandidate)
                let movesBefore = controller.pinMovesAppliedForTest
                let passes = controller.wholeListPassesForTest
                let opensBefore = controller.viewerOpensIssuedForTest
                var sawPresent = false
                controller.onViewerPresentForTest = { _ in sawPresent = true }
                defer { controller.onViewerPresentForTest = nil }
                controller.pinForTest(pinItem.id, true)
                #expect(controller.readingForTest, "held viewer tap: read is due")
                controller.tapForTest(tapTarget.id)
                #expect(controller.heldForTest == 1, "held viewer tap: tap is held")
                try await until(controller, "held media tap opens viewer during landing", each: {
                    controller.view.layoutIfNeeded()
                    controller.collectionView.layoutIfNeeded()
                }) {
                    controller.viewerOpensIssuedForTest > opensBefore
                        && !controller.readingForTest && controller.heldForTest == 0
                        && controller.pinMovesAppliedForTest > movesBefore
                }
                #expect(sawPresent, "held media tap issued viewer open")
                #expect(controller.lastViewerItemCountForTest >= 2_000, "viewer opened with the full gallery order")
                #expect(controller.wholeListPassesForTest == passes, "held media tap landing: no whole-list pass on main")
                pinnedHere.append(pinItem)
            }

            // Structural round 5: clock advances across midnight from January 2027 to February 2027
            // and a new February photo arrives on the 2,400-item gallery, inserting the new month
            // before January 2027 via steps under 8.3 ms with `wholeListPassesForTest` flat.
            let jan2027 = ChatGalleryRules.Month(year: 2027, month: 1)
            let feb2027 = ChatGalleryRules.Month(year: 2027, month: 2)
            try #require(!controller.sectionIdentifiersForTest.contains(.month(.media, feb2027)), "February 2027 not yet present")
            try #require(controller.sectionIdentifiersForTest.contains(.month(.media, jan2027)), "January 2027 present before rollover")
            do {
                let appliesBefore = controller.readAgainAppliesForTest.count
                let listAppliesBefore = controller.listAppliesForTest.count
                let passes = controller.wholeListPassesForTest
                let febMessageID = UUID()
                clockNow = try #require(Calendar.current.date(from: DateComponents(year: 2027, month: 2, day: 1, hour: 0, minute: 5)))
                let febMedia = ChatMedia(id: "\(febMessageID.uuidString)/0", index: 0, kind: .photo, aspect: 1, file: soloFile, state: .ready)
                var febMessage = ChatMessage(
                    id: febMessageID, sender: model.me, isOwn: true, text: "", date: clockNow, canUnsend: true
                )
                febMessage.media = [febMedia]
                var updatedHistory = model.messages(in: chat)
                updatedHistory.append(febMessage)
                model.replaceHistory(updatedHistory, in: chat)
                #expect(controller.readingForTest, "month rollover: read is due")
                let target = saveable[Int.random(in: 0..<saveable.count, using: &random)].id
                var answer: Bool?
                controller.saveForTest(target) { answer = $0 }
                #expect(controller.heldForTest == 1, "month rollover: Save is held")
                try await until(controller, "month rollover lands at 2,400+ items", each: {
                    controller.view.layoutIfNeeded()
                    controller.collectionView.layoutIfNeeded()
                }) {
                    answer != nil && !controller.readingForTest && controller.heldForTest == 0
                        && controller.readAgainAppliesForTest.count > appliesBefore
                }
                #expect(answer == true)
                let hasFebItem = controller.listedForTest.contains { $0.message == febMessageID }
                #expect(hasFebItem, "February 2027 photo listed after rollover")
                let sections = controller.sectionIdentifiersForTest
                let febIndex = try #require(sections.firstIndex(of: .month(.media, feb2027)), "February 2027 section inserted")
                let janIndex = try #require(sections.firstIndex(of: .month(.media, jan2027)), "January 2027 section kept")
                #expect(febIndex < janIndex, "February 2027 inserted before January 2027")
                #expect(controller.wholeListPassesForTest == passes, "month rollover: no whole-list pass on main")
                let rolloverBySection = controller.listAppliesForTest.dropFirst(listAppliesBefore).allSatisfy(\.bySection)
                #expect(rolloverBySection, "month rollover landed via steps")
                let rolloverCPU = try #require(controller.readAgainCPUForTest.last)
                #expect(rolloverCPU < Duration.microseconds(8_300), "month rollover CPU \(rolloverCPU) under 8.3 ms")
            }

            // Structural round 6: an unsend that empties a month section, with a held Save.
            do {
                let hasSolo = controller.listedForTest.contains { $0.message == soloMessageID }
                try #require(hasSolo)
                let appliesBefore = controller.readAgainAppliesForTest.count
                let passes = controller.wholeListPassesForTest
                model.unsend(soloMessageID, in: chat)
                #expect(controller.readingForTest, "unsend emptying month: read is due")
                let target = saveable[Int.random(in: 0..<saveable.count, using: &random)].id
                var answer: Bool?
                controller.saveForTest(target) { answer = $0 }
                #expect(controller.heldForTest == 1, "unsend emptying month: Save is held")
                try await until(controller, "unsend emptying month lands", each: {
                    controller.view.layoutIfNeeded()
                    controller.collectionView.layoutIfNeeded()
                }) {
                    answer != nil && !controller.readingForTest && controller.heldForTest == 0
                        && controller.readAgainAppliesForTest.count > appliesBefore
                }
                #expect(answer == true)
                let stillHasSolo = controller.listedForTest.contains { $0.message == soloMessageID }
                #expect(!stillHasSolo)
                #expect(controller.wholeListPassesForTest == passes, "unsend emptying month: no whole-list pass on main")
            }

            // Random rounds: pins and unpins through `pinForTest`, plus downloads landing.
            let rounds = 10
            var downloads = 0
            for round in 0..<rounds {
                let passes = controller.wholeListPassesForTest
                let movesBefore = controller.pinMovesAppliedForTest
                var expectsPinMove = false
                var downloadID: String?
                switch Int.random(in: 0..<3, using: &random) {
                case 0 where !pinnedHere.isEmpty:
                    expectsPinMove = true
                    controller.pinForTest(pinnedHere.removeLast().id, false)
                case 1 where !remote.isEmpty && downloads < 2:
                    downloads += 1
                    let item = remote.removeLast()
                    downloadID = item.id
                    model.loadGalleryItem(item, in: chat)
                    // The download starts and later lands on its own; wait for the read to begin.
                    try await until(controller, "round \(round): the download starts") { controller.readingForTest }
                default:
                    expectsPinMove = true
                    var at = Int.random(in: 0..<pinnable.count, using: &random)
                    while pinnedHere.contains(where: { $0.id == pinnable[at].id }) { at = (at + 1) % pinnable.count }
                    let other = pinnable[at]
                    pinnedHere.append(other)
                    controller.pinForTest(other.id, true)
                }
                #expect(controller.readingForTest, "round \(round): a read is due")
                let target = saveable[Int.random(in: 0..<saveable.count, using: &random)].id
                var answer: Bool?
                controller.saveForTest(target) { answer = $0 }
                #expect(controller.heldForTest == 1, "round \(round): the action is held")
                try await until(controller, "round \(round): the action ran and the landing applied", each: {
                    controller.view.layoutIfNeeded()
                    controller.collectionView.layoutIfNeeded()
                }) {
                    answer != nil && !controller.readingForTest && controller.heldForTest == 0
                        && (!expectsPinMove || controller.pinMovesAppliedForTest > movesBefore)
                        && (downloadID.map { id in controller.listedForTest.first { $0.id == id }?.media?.state == .ready } ?? true)
                }
                #expect(answer == true, "round \(round): the item is still there")
                #expect(controller.wholeListPassesForTest == passes, "round \(round): no pass over the whole list on the main thread")
            }

            let frame = Duration.microseconds(8_300)
            let holds = Array(controller.holdsForTest.dropFirst(holdsStart))
            let holdsCPU = Array(controller.holdsCPUForTest.dropFirst(holdsStart))
            let applies = Array(controller.readAgainAppliesForTest.dropFirst(appliesStart))
            let appliesCPU = Array(controller.readAgainCPUForTest.dropFirst(appliesStart))
            let listApplies = Array(controller.listAppliesForTest.dropFirst(listAppliesStart))
            let bySection = listApplies.filter(\.bySection).map(\.cost)
            #expect(!bySection.isEmpty, "landings apply section by section")
            let allBySection = listApplies.allSatisfy(\.bySection)
            #expect(allBySection, "no landing fell back to a whole-list apply")
            #expect(controller.wholeListPassesForTest == passesStart, "wholeListPassesForTest unchanged across all rounds")
            #expect(controller.pinMovesAppliedForTest >= initialPins.count + 2, "pin moves went through movePinned")
            #expect(controller.pinMoveCPUForTest.count == controller.pinMovesAppliedForTest, "every applied pin move recorded a CPU sample")
            #expect(controller.pinMovesDiscardedForTest == 0, "no pin move was discarded")
            #expect(holds.count >= rounds + 2)
            #expect(!applies.isEmpty)
            let worstHold = holds.max() ?? .zero
            let worstApply = applies.max() ?? .zero
            var worstHoldCPU = holdsCPU.max() ?? .zero
            if let deferredOpenCPU = controller.deferredOpenOwnCPUForTest {
                worstHoldCPU = max(worstHoldCPU, deferredOpenCPU)
            }
            let worstApplyCPU = appliesCPU.max() ?? .zero
            print("gallery 3000 list (seed \(seed)): \(bySection.count) section-by-section applies, worst \(bySection.max() ?? .zero); whole-list applies \(listApplies.filter { !$0.bySection }.map(\.cost))")
            print("gallery 3000 gate (seed \(seed)): \(holds.count) held actions, worst hold CPU \(worstHoldCPU) (wall \(worstHold)); \(applies.count) landings (\(controller.pinMovesAppliedForTest) pin moves) over \(listed.count) items, worst landing CPU \(worstApplyCPU) (wall \(worstApply))")
            if let own = controller.deferredOpenOwnCPUForTest,
               let present = controller.deferredOpenPresentCPUForTest,
               let total = controller.deferredOpenTurnCPUForTest {
                print("viewer open: own \(own) present \(present) total \(total)")
            }
            printViewerPhases(controller)
            printLandingPhases(controller, from: listAppliesStart)
            // Under one frame at 120 Hz (< 8.3 ms), in the main thread's own CPU time, its layout pass included.
            #expect(worstHoldCPU < frame, "worst hold CPU \(worstHoldCPU)")
            #expect(worstApplyCPU < frame, "worst landing CPU \(worstApplyCPU)")
        }
    }

    /// With Hide Media enabled on Trail Crew's 2,400-item gallery and connected through the real
    /// `ChatGalleryBridge` + `ConversationViewController` + `HiddenVisit.noteElsewhereChanges`,
    /// incremental notes keep every landing, pin move, and held action under 8.3 ms of main-thread
    /// CPU with zero whole-list passes on main (review round 2, 3.5).
    @MainActor @Test func aHeldTapAndAReadAgainStayUnderAFrameWithHideMedia() async throws {
        var random = SplitMix(seed: 0x2545_f499)
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        await model.picturesWritten()
        model.setHidesMedia(true, for: chat)

        // One own photo in its own month (January 2027) so unsending it empties an existing month.
        let soloFile = try #require(model.galleryPhotoFiles.first)
        let soloDate = try #require(Calendar.current.date(from: DateComponents(year: 2027, month: 1, day: 15, hour: 12)))
        let soloMessageID = UUID()
        let soloMedia = ChatMedia(id: "\(soloMessageID.uuidString)/0", index: 0, kind: .photo, aspect: 1, file: soloFile, state: .ready)
        var history = model.messages(in: chat)
        var soloMessage = ChatMessage(
            id: soloMessageID, sender: model.me, isOwn: true, text: "", date: soloDate, canUnsend: true
        )
        soloMessage.media = [soloMedia]
        history.append(soloMessage)
        model.replaceHistory(history, in: chat)
        try #require(model.summary(chat)?.hidesMedia == true)

        // Exact workload counts from Trail Crew's `.media` fixture (2,400 gallery-only items +
        // `soloMessage` = 2,401 listed; every distinct gallery-only media message tracked in
        // `mediaElsewhere`): require the full workload before taking any baseline or measurement.
        let loadedHere = Set(model.messages(in: chat).map(\.id))
        var expectedItems = [ChatGalleryItem]()
        var cursor: ChatGalleryCursor?
        repeat {
            let page = await model.galleryPage(.media, in: chat, after: cursor, includeHidden: true)
            expectedItems += page.items
            cursor = page.next
        } while cursor != nil
        let expectedListed = expectedItems.count
        let expectedTracked = Set(expectedItems.lazy.map(\.message).filter { !loadedHere.contains($0) })
        try #require(expectedListed == 2_401, "Trail Crew fixture has 2,400 gallery-only media plus soloMessage")
        // Full workload, not a loosened check: Trail Crew's 2,400 gallery-only media share 1,200
        // messages (two attachments each: `Self.id(400_000 + i / 2)` in `MessagesFixtures+Gallery.swift:267`),
        // and the visit tracks messages, not attachments, so 1,200 is every one. The 2,401 listed count
        // measures the 2,400 media, and later asserts require `mediaElsewhere == expectedTracked` exactly.
        try #require(expectedTracked.count >= 1_200, "Trail Crew fixture tracks all gallery-only media messages")

        let messages = MessagesViewController(model: model, style: .pane)
        try await withWindow(root: messages) { messagesWindow in
            let conversation = ConversationViewController(conversation: chat, model: model, host: messages)
            conversation.loadViewIfNeeded()
            conversation.view.frame = messagesWindow.bounds
            conversation.view.layoutIfNeeded()
            // Confirmed owner showing the chat's loaded media (`soloMessage`), so `mayShow` stays open
            // across synchronous `noteItems()` in `showAllForTest()` without prompting Face ID.
            conversation.hiddenVisit.confirm()
            conversation.showAllHidden()
            let bridge = ChatGalleryBridge(messages: messages, conversation: conversation)

            let controller = ChatInfoViewController(state: ChatInfoState(model: model, conversation: chat), host: bridge, onFold: nil)
            embedChild(controller, in: messages)
            defer { removeChild(controller) }
            controller.measuresLayoutForTest = true

            // Wait for the initial covered page to land and note into the real visit, then Show All.
            try await until(controller, "Hide Media initial page settles and notes", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                controller.coverListed && !controller.readingForTest && controller.pageReadsForTest == 0
                    && !conversation.hiddenVisit.mediaElsewhere.isEmpty
            }
            let initialListed = controller.listedForTest.count
            controller.showAllForTest()
            try await until(controller, "initial Show All lists loaded Hide Media items", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                controller.listedForTest.count > initialListed && !controller.readingForTest
            }

            // Load and reveal every page of Trail Crew's `.media` tab so the full 2,400-item fixture is
            // listed and tracked in the real visit before any baseline or measurement.
            var pages = 0
            while !controller.tabAtEndForTest
                || controller.listedForTest.count < expectedListed
                || conversation.hiddenVisit.mediaElsewhere != expectedTracked {
                let list = controller.collectionView!
                if !controller.tabAtEndForTest {
                    let trackedBefore = conversation.hiddenVisit.mediaElsewhere.count
                    let listedBefore = controller.listedForTest.count
                    try await until(controller, "Hide Media page joins and notes", each: {
                        controller.view.layoutIfNeeded()
                        list.layoutIfNeeded()
                        if conversation.hiddenVisit.mediaElsewhere.count == trackedBefore
                            && controller.listedForTest.count == listedBefore
                            && controller.pageReadsForTest == 0 && !controller.tabAtEndForTest {
                            list.contentOffset.y = max(0, list.contentSize.height - list.bounds.height)
                            list.layoutIfNeeded()
                        }
                    }) {
                        (conversation.hiddenVisit.mediaElsewhere.count > trackedBefore
                            || controller.listedForTest.count > listedBefore
                            || controller.tabAtEndForTest)
                            && !controller.readingForTest && controller.pageReadsForTest == 0
                    }
                }
                if !conversation.hiddenVisit.mediaElsewhere.isSubset(of: conversation.hiddenVisit.shown) {
                    let listedBeforeShowAll = controller.listedForTest.count
                    controller.showAllForTest()
                    // `showAllHidden` updates `hiddenVisit.shown` synchronously while
                    // `ChatGalleryBridge.galleryObserveVisit` delivers `controller.update()` on a
                    // later turn; wait until the newly revealed items are actually listed.
                    try await until(controller, "Show All lists newly paged Hide Media items", each: {
                        controller.view.layoutIfNeeded()
                        controller.collectionView.layoutIfNeeded()
                    }) {
                        conversation.hiddenVisit.mediaElsewhere.isSubset(of: conversation.hiddenVisit.shown)
                            && controller.listedForTest.count > listedBeforeShowAll
                            && !controller.readingForTest
                    }
                }
                pages += 1
                try #require(pages <= 40, "no more pages than the tab has")
            }
            controller.collectionView.contentOffset.y = 0
            controller.view.layoutIfNeeded()
            controller.collectionView.layoutIfNeeded()
            try await until(controller, "full Hide Media gallery settles before measured rounds", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                controller.tabAtEndForTest
                    && controller.listedForTest.count == expectedListed
                    && conversation.hiddenVisit.mediaElsewhere == expectedTracked
                    && !controller.readingForTest && controller.pageReadsForTest == 0
                    && !controller.listedForTest.contains { $0.media?.state == .loading }
            }
            try #require(controller.listedForTest.count == expectedListed, "all \(expectedListed) Hide Media items listed before measurement")
            try #require(conversation.hiddenVisit.mediaElsewhere == expectedTracked, "all \(expectedTracked.count) Hide Media messages tracked before measurement")

            let passesStart = controller.wholeListPassesForTest
            let appliesStart = controller.readAgainAppliesForTest.count
            let holdsStart = controller.holdsForTest.count
            let listAppliesStart = controller.listAppliesForTest.count

            let listed = controller.listedForTest
            let saveable = listed.filter {
                $0.message != soloMessageID && $0.media?.state == .ready && $0.media?.file != nil
            }.sorted { $0.id < $1.id }
            let pinnable = listed.filter {
                $0.message != soloMessageID && !$0.isPinned && $0.media?.state != .unavailable
            }.sorted { $0.id < $1.id }
            try #require(saveable.count >= 12 && pinnable.count >= 12)

            // Unpin every pinned item, then pin one with a held Save, then unsend `soloMessage`, then
            // random pin/unpin rounds with held Saves — all through the real bridge with Hide Media on.
            let initialPins = listed.filter(\.isPinned).sorted { $0.id < $1.id }
            try #require(!initialPins.isEmpty)
            for item in initialPins {
                let movesBefore = controller.pinMovesAppliedForTest
                controller.pinForTest(item.id, false)
                try await until(controller, "Hide Media unpin \(item.id) applies", each: {
                    controller.view.layoutIfNeeded()
                    controller.collectionView.layoutIfNeeded()
                }) {
                    !controller.readingForTest && controller.pinMovesAppliedForTest > movesBefore
                }
            }
            // Collapsing `.pinned(.media)` under Hide Media's `.coverRow` can pull a `.remote` photo
            // tile onto screen; wait for any auto-triggered download to settle (still measured) so
            // its completion does not race a later pin move's off-main plan.
            try await until(controller, "Hide Media auto-downloads settle after unpinning", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.readingForTest && !controller.listedForTest.contains { $0.media?.state == .loading }
            }
            var pinnedHere = [ChatGalleryItem]()
            let firstPin = pinnable.first { controller.cellForTest($0.id) != nil } ?? pinnable[0]
            do {
                let movesBefore = controller.pinMovesAppliedForTest
                controller.pinForTest(firstPin.id, true)
                let target = saveable[Int.random(in: 0..<saveable.count, using: &random)].id
                var answer: Bool?
                controller.saveForTest(target) { answer = $0 }
                #expect(controller.heldForTest == 1)
                try await until(controller, "Hide Media first pin and Save apply", each: {
                    controller.view.layoutIfNeeded()
                    controller.collectionView.layoutIfNeeded()
                }) {
                    answer != nil && !controller.readingForTest && controller.heldForTest == 0
                        && controller.pinMovesAppliedForTest > movesBefore
                }
                #expect(answer == true)
                pinnedHere.append(firstPin)
            }
            do {
                let appliesBefore = controller.readAgainAppliesForTest.count
                model.unsend(soloMessageID, in: chat)
                let target = saveable[Int.random(in: 0..<saveable.count, using: &random)].id
                var answer: Bool?
                controller.saveForTest(target) { answer = $0 }
                #expect(controller.heldForTest == 1)
                try await until(controller, "Hide Media unsend lands", each: {
                    controller.view.layoutIfNeeded()
                    controller.collectionView.layoutIfNeeded()
                }) {
                    answer != nil && !controller.readingForTest && controller.heldForTest == 0
                        && controller.readAgainAppliesForTest.count > appliesBefore
                }
                #expect(answer == true)
            }
            let rounds = 6
            for round in 0..<rounds {
                let movesBefore = controller.pinMovesAppliedForTest
                if !pinnedHere.isEmpty, Bool.random(using: &random) {
                    controller.pinForTest(pinnedHere.removeLast().id, false)
                } else {
                    var at = Int.random(in: 0..<pinnable.count, using: &random)
                    while pinnedHere.contains(where: { $0.id == pinnable[at].id }) { at = (at + 1) % pinnable.count }
                    let other = pinnable[at]
                    pinnedHere.append(other)
                    controller.pinForTest(other.id, true)
                }
                let target = saveable[Int.random(in: 0..<saveable.count, using: &random)].id
                var answer: Bool?
                controller.saveForTest(target) { answer = $0 }
                #expect(controller.heldForTest == 1)
                try await until(controller, "Hide Media round \(round) lands", each: {
                    controller.view.layoutIfNeeded()
                    controller.collectionView.layoutIfNeeded()
                }) {
                    answer != nil && !controller.readingForTest && controller.heldForTest == 0
                        && controller.pinMovesAppliedForTest > movesBefore
                }
                #expect(answer == true)
            }

            let frame = Duration.microseconds(8_300)
            let holdsCPU = Array(controller.holdsCPUForTest.dropFirst(holdsStart))
            let appliesCPU = Array(controller.readAgainCPUForTest.dropFirst(appliesStart))
            let listApplies = Array(controller.listAppliesForTest.dropFirst(listAppliesStart))
            #expect(controller.listedForTest.count == expectedListed - 1, "all 2,400 gallery-only Hide Media items remain listed")
            #expect(conversation.hiddenVisit.mediaElsewhere == expectedTracked, "real visit tracks all \(expectedTracked.count) Hide Media messages")
            #expect(controller.wholeListPassesForTest == passesStart, "Hide Media rounds: zero whole-list passes on main")
            let allBySection = listApplies.allSatisfy(\.bySection)
            #expect(allBySection, "Hide Media rounds: no landing fell back to a whole-list apply")
            #expect(controller.pinMoveCPUForTest.count == controller.pinMovesAppliedForTest, "every applied pin move recorded a CPU sample")
            #expect(controller.pinMovesDiscardedForTest == 0)
            #expect(!holdsCPU.isEmpty && !appliesCPU.isEmpty)
            var worstHoldCPU = holdsCPU.max() ?? .zero
            if let deferredOpenCPU = controller.deferredOpenOwnCPUForTest {
                worstHoldCPU = max(worstHoldCPU, deferredOpenCPU)
            }
            let worstApplyCPU = appliesCPU.max() ?? .zero
            print("gallery 3000 hide-media bridge: \(holdsCPU.count) holds (worst CPU \(worstHoldCPU)); \(appliesCPU.count) landings (worst CPU \(worstApplyCPU)) over \(conversation.hiddenVisit.mediaElsewhere.count) tracked media")
            if let own = controller.deferredOpenOwnCPUForTest,
               let present = controller.deferredOpenPresentCPUForTest,
               let total = controller.deferredOpenTurnCPUForTest {
                print("viewer open: own \(own) present \(present) total \(total)")
            }
            printViewerPhases(controller)
            printLandingPhases(controller, from: listAppliesStart)
            #expect(worstHoldCPU < frame, "Hide Media worst hold CPU \(worstHoldCPU)")
            #expect(worstApplyCPU < frame, "Hide Media worst landing CPU \(worstApplyCPU)")
        }
    }

    /// A deferred viewer open splits our own main-thread CPU (pre-lease setup, viewer init,
    /// `viewDidLoad`, `viewWillAppear`, first `viewDidLayoutSubviews`, and first cell
    /// configuration) from UIKit's presentation/commit CPU without double-counting nested phases
    /// or doing O(items) work on main.
    @MainActor @Test func deferredViewerOpenMeasuresOwnAndPresentCPUWithoutPerItemWork() async throws {
        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        await model.picturesWritten()
        let photoFile = try #require(model.galleryPhotoFiles.first)

        try await withEmbeddedInfo(model, chat, host: host, now: { Date() }) { controller, _ in
            controller.measuresLayoutForTest = true
            try await until(controller, "initial gallery page settles", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.listedForTest.isEmpty && !controller.readingForTest && controller.pageReadsForTest == 0
                    && !controller.listedForTest.contains { $0.media?.state == .loading }
            }
            let listed = controller.listedForTest
            let pinItem = try #require(listed.first { !$0.isPinned && $0.media?.state != .unavailable })
            let tapTarget = try #require(listed.first {
                $0.id != pinItem.id && $0.media?.state == .ready && $0.media?.file != nil
            })
            let passesBefore = controller.wholeListPassesForTest
            let movesBefore = controller.pinMovesAppliedForTest
            let opensBefore = controller.viewerOpensIssuedForTest

            controller.pinForTest(pinItem.id, true)
            #expect(controller.readingForTest)
            controller.tapForTest(tapTarget.id)
            #expect(controller.heldForTest == 1)
            try await until(controller, "deferred viewer open completes", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
                controller.viewerForTest?.view.layoutIfNeeded()
            }) {
                controller.viewerOpensIssuedForTest > opensBefore
                    && !controller.readingForTest && controller.heldForTest == 0
                    && controller.pinMovesAppliedForTest > movesBefore
                    && controller.deferredOpenCPUForTest != nil
                    && controller.deferredOpenOwnCPUForTest != nil
            }
            let own = try #require(controller.deferredOpenOwnCPUForTest)
            let present = try #require(controller.deferredOpenPresentCPUForTest)
            let total = try #require(controller.deferredOpenTurnCPUForTest)
            #expect(own > .zero, "deferred open own CPU is positive")
            #expect(present >= .zero, "deferred open present CPU is non-negative")
            #expect(total >= present, "deferred open total CPU covers present CPU")
            #expect(own < Duration.microseconds(8_300), "deferred open own CPU \(own) under 8.3 ms")
            #expect(controller.wholeListPassesForTest == passesBefore, "deferred viewer open ran no whole-list pass on main")
        }

        let count = 2_400
        let now = Date()
        var items: [MediaViewerItem] = []
        items.reserveCapacity(count)
        var mediaIDs = Set<String>()
        mediaIDs.reserveCapacity(count)
        for _ in 0..<count {
            let messageID = UUID()
            let mediaID = "\(messageID.uuidString)/0"
            let media = ChatMedia(id: mediaID, index: 0, kind: .photo, aspect: 1, file: photoFile, state: .ready)
            items.append(MediaViewerItem(media: media, message: messageID, sender: "Alex", date: now))
            mediaIDs.insert(mediaID)
        }
        let source = StubViewerSource()
        let pictures = ChatMediaPictures()
        let root = UIViewController()
        try await withWindow(root: root) { window in
            defer { pictures.cancelAll() }
            var phases: [(phase: String, cpu: Duration)] = []
            let startCPU = ChatInfoViewController.threadCPU()
            let viewer = MediaViewerController(items: items, index: count / 2, source: source, pictures: pictures, mediaIDs: mediaIDs)
            let initCPU = ChatInfoViewController.threadCPU() - startCPU
            phases.append(("init", initCPU))
            viewer.onOpenPhaseCPUForTest = { phase, cpu in
                phases.append((phase, cpu))
            }
            viewer.loadViewIfNeeded()
            viewer.view.frame = window.bounds
            window.addSubview(viewer.view)
            defer { viewer.view.removeFromSuperview() }
            viewer.viewWillAppear(false)
            viewer.view.setNeedsLayout()
            viewer.view.layoutIfNeeded()
            let totalCPU = ChatInfoViewController.threadCPU() - startCPU
            // A subsequent layout pass must not re-report first layout or first cell.
            viewer.view.setNeedsLayout()
            viewer.view.layoutIfNeeded()

            let names = phases.map(\.phase)
            #expect(names.filter { $0 == "viewDidLoad" }.count == 1)
            #expect(names.filter { $0 == "viewWillAppear" }.count == 1)
            #expect(names.filter { $0 == "viewDidLayoutSubviews" }.count == 1)
            #expect(names.filter { $0 == "cellForItemAt" }.count == 1)
            let sumCPU = phases.reduce(Duration.zero) { $0 + $1.cpu }
            var phaseMap: [String: Duration] = [:]
            for (phase, cpu) in phases { phaseMap[phase, default: .zero] += cpu }
            let ownCPU = ["init", "viewDidLoad", "viewWillAppear", "viewDidLayoutSubviews", "cellForItemAt"]
                .reduce(Duration.zero) { $0 + (phaseMap[$1] ?? .zero) }
            let presentCPU = totalCPU > ownCPU ? totalCPU - ownCPU : .zero
            printViewerPhasesLine("VIEWER-PHASES-2400", phases: phaseMap, present: presentCPU)
            print("VIEWER-2400 total=\(formatMs(totalCPU)) own=\(formatMs(ownCPU)) present=\(formatMs(presentCPU))")
            #expect(sumCPU > .zero, "viewer open phases recorded positive CPU")
            #expect(sumCPU <= totalCPU, "viewer open phases (\(sumCPU)) do not double-count against total (\(totalCPU))")
            #expect(ownCPU < Duration.microseconds(8_300), "2,400-item viewer own open CPU \(ownCPU) under 8.3 ms")
        }
    }
    #endif
}

#if os(iOS)
@MainActor
private final class StubViewerSource: MediaViewerSource {
    func viewerTile(for item: MediaViewerItem) -> ChatMediaTile? { nil }
    func viewerHide(_ item: MediaViewerItem?) {}
    func viewerSay(_ text: String) {}
    func viewerSetChrome(visible: Bool) {}
}
#endif
