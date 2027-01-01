#if canImport(UIKit)
import BrowserCore
import DesignSystem
@testable import FeatureUI
import Foundation
import Testing
import UIKit

/// In the row "Delivered" takes over, so nothing moves when it does.
@MainActor
@Suite(.serialized) struct SendingBarTests {
    private let me = ChatPerson(id: MessagesFixtureModel.id(0), name: "Abe", handle: "abe")
    private let date = Date(timeIntervalSince1970: 1_796_472_000)

    private func video(_ number: Int, _ delivery: ChatDelivery) -> ChatMessage {
        var message = text(number, delivery)
        message.text = ""
        message.media = [ChatMedia(id: "\(number)/0", index: 0, kind: .video, aspect: 0.5625, durationSeconds: 22)]
        return message
    }

    private func text(_ number: Int, _ delivery: ChatDelivery) -> ChatMessage {
        ChatMessage(
            id: MessagesFixtureModel.id(900 + number), sender: me, isOwn: true, text: "words", date: date.addingTimeInterval(Double(number)),
            delivery: delivery
        )
    }

    private func statuses(_ messages: [ChatMessage], uploadAhead: Bool = false) -> [ChatTimeline.Status?] {
        ChatTimeline(messages: messages, isGroup: false, now: date, uploadAhead: uploadAhead).rows
            .compactMap { if case .bubble(_, let bubble) = $0 { bubble.status } else { nil } }
    }

    private func row(_ messages: [ChatMessage], fonts: ChatFonts) throws -> ChatRowLayout {
        try #require(ChatMeasurer.measure(
            ChatTimeline(messages: messages, isGroup: false, now: date).rows, width: 390, isGroup: false, fonts: fonts
        ).last)
    }

    @Test func eachMessageSaysWhereItStands() {
        #expect(statuses([video(1, .sending)]) == [.uploading])
        // Two on their way: the first goes, the next waits its turn; a text only as the last.
        #expect(statuses([video(1, .sending), video(2, .sending)]) == [.uploading, .waitingTurn])
        #expect(statuses([video(1, .sending), text(2, .sending), text(3, .sending)]) == [.uploading, nil, .waitingTurn])
        #expect(statuses([video(1, .delivered), video(2, .sending)]) == [nil, .uploading])
        // The tail of a chat knows what is ahead.
        #expect(statuses([text(1, .sending)]) == [.delivery(.sending)])
        #expect(statuses([text(1, .sending)], uploadAhead: true) == [.waitingTurn])
        #expect(statuses([video(1, .failed)]) == [.failed])
    }

    /// Someone's video: the row stands from the first frame and stays when the video is here, so
    /// nothing under it moves. The chat opened again has no such row.
    @Test func someonesVideoSaysHowFarItIsAndItsRowStays() throws {
        let ana = ChatPerson(id: MessagesFixtureModel.id(1), name: "Ana", handle: "ana"), fonts = ChatFonts(category: .large)
        func theirs(_ state: ChatMedia.State, edited: Bool = false) -> ChatMessage {
            var message = ChatMessage(id: MessagesFixtureModel.id(950), sender: ana, isOwn: false, text: "", date: date)
            message.isEdited = edited
            message.media = [ChatMedia(id: "950/0", index: 0, kind: .video, aspect: 0.5625, durationSeconds: 22, state: state)]
            return message
        }
        func row(_ state: ChatMedia.State, kept: Bool = false) throws -> ChatRowLayout {
            let timeline = ChatTimeline(messages: [theirs(state)], isGroup: false, now: date, keepsRow: kept ? [theirs(state).id] : [])
            return try #require(ChatMeasurer.measure(timeline.rows, width: 390, isGroup: false, fonts: fonts).last)
        }
        let waits = try row(.remote), loads = try row(.loading), here = try row(.ready, kept: true), opened = try row(.ready)
        #expect(waits.footerBar == nil && here.footerBar == nil && loads.footerBar == nil && loads.footerIsSendRow)
        #expect(waits.height == loads.height && here.height == loads.height && opened.height < loads.height)
        // One that waits for a tap keeps "Edited", the way to its earlier texts, in that row.
        let edited = ChatTimeline(messages: [theirs(.remote, edited: true)], isGroup: false, now: date)
        #expect(ChatMeasurer.measure(edited.rows, width: 390, isGroup: false, fonts: fonts).last?.footerIsSendRow == false && waits.footerIsSendRow)
        // The plan carries it on from one change to the next.
        #expect(ChatRowsPlan.make(old: [], new: [loads], basis: 0).sending.received == [theirs(.ready).id])
        let came = ChatRowsPlan.make(old: [loads], new: [here], basis: 0)
        #expect(came.sending.received == [theirs(.ready).id])
        #expect(came.changedInPlace == [0], "a cell kept off screen hears that it came, though its size stays")

        let cell = ChatMessageCell(frame: CGRect(x: 0, y: 0, width: 390, height: loads.height)), pictures = ChatMediaPictures()
        func show(_ layout: ChatRowLayout, _ fraction: Double?) {
            let media = ChatMediaContext(pictures: pictures, stackTop: { _ in 0 }, transfer: { _ in fraction })
            cell.configure(layout, fonts: fonts, pictures: ChatPictures(), media: media)
        }
        show(loads, nil)
        #expect(cell.sendingBarForTest == nil && cell.comingForTest?.textForTest == nil, "nothing is said of a quick one")
        pictures.comings[theirs(.loading).id] = PhotoComing(since: CACurrentMediaTime() - 2)
        cell.setTransfer(0.5)
        #expect(cell.comingForTest?.textForTest == MessagesWording.takingShape && cell.accessibilityValue == MessagesWording.share(50))
        #expect(cell.comingForTest?.isLitForTest == false, "off screen no light runs")
        #expect(pictures.comings[theirs(.loading).id]?.share == 0 && pictures.heardAt == 0, "made ready ahead, it counts for nothing yet")
        cell.comeInSight()
        cell.setTransfer(0.5)
        #expect(pictures.comings[theirs(.loading).id]?.share == 0.5 && pictures.heardAt > 0)
        show(waits, nil)
        #expect(cell.comingForTest?.textForTest == nil && cell.accessibilityValue == nil)
        #expect(pictures.comings[theirs(.loading).id] == nil, "a tap starts anew")
        show(loads, nil)
        cell.setTransfer(0.5)
        cell.prepareForReuse()
        #expect(cell.accessibilityValue == nil, "a row of another kind says nothing of it")
    }

    /// Once the photo in front is here, the words are about the ones that are not.
    @Test func anAlbumSaysHowManyMoreCome() throws {
        let ana = ChatPerson(id: MessagesFixtureModel.id(1), name: "Ana", handle: "ana"), fonts = ChatFonts(category: .large)
        var message = ChatMessage(id: MessagesFixtureModel.id(951), sender: ana, isOwn: false, text: "", date: date)
        message.media = (0..<4).map { ChatMedia(id: "951/\($0)", index: $0, kind: .photo, aspect: 1, state: $0 == 0 ? .ready : .loading) }
        let layout = try #require(ChatMeasurer.measure(ChatTimeline(messages: [message], isGroup: false, now: date).rows, width: 390, isGroup: false, fonts: fonts).last)
        #expect(layout.media != nil)
        for (front, words) in [(0, MessagesWording.moreOnTheWay(3)), (1, MessagesWording.developing)] {
            let cell = ChatMessageCell(frame: CGRect(x: 0, y: 0, width: 390, height: layout.height)), pictures = ChatMediaPictures()
            pictures.comings[message.id] = PhotoComing(since: CACurrentMediaTime() - 2)
            cell.configure(layout, fonts: fonts, pictures: ChatPictures(), media: ChatMediaContext(pictures: pictures, stackTop: { _ in front }, transfer: { _ in 0 }))
            #expect(cell.comingForTest?.textForTest == words)
        }
    }

    @Test func severalLoadAsOne() {
        var message = video(1, .delivered)
        message.media = (0..<4).map { ChatMedia(id: "1/\($0)", index: $0, kind: .photo, aspect: 1, state: $0 < 2 ? .ready : .loading) }
        #expect(ChatTimeline.received(message, transfer: nil) == 0.5)
        #expect(ChatTimeline.received(message, transfer: 0.5) == 0.625)
    }

    /// Its row goes for a moment; the message after it says that it waits until it is sent, never
    /// nothing in between.
    @Test func whatFollowsAnUploadNeverGoesBlank() throws {
        let messages = [video(1, .delivered), text(2, .sending)]
        func kept(_ messages: [ChatMessage]) -> ChatTimeline {
            ChatTimeline(messages: messages, isGroup: false, now: date, keepsRow: [messages[0].id], waited: [text(2, .sending).id])
        }
        func statuses(_ timeline: ChatTimeline) -> [ChatTimeline.Status?] {
            timeline.rows.compactMap { if case .bubble(_, let bubble) = $0 { bubble.status } else { nil } }
        }
        #expect(statuses(kept(messages)) == [.keptRow, .waitingTurn])
        #expect(statuses(kept([video(1, .delivered), text(2, .sent)])) == [.keptRow, .delivery(.sent)])
        #expect(statuses(kept([video(1, .failed), text(2, .sending)])) == [.failed, .waitingTurn])

        let fonts = ChatFonts(category: .large)
        func rows(_ timeline: ChatTimeline) -> [ChatRowLayout] { ChatMeasurer.measure(timeline.rows, width: 390, isGroup: false, fonts: fonts) }
        let going = rows(ChatTimeline(messages: [video(1, .sending), text(2, .sending)], isGroup: false, now: date))
        let ended = rows(kept(messages)), closed = rows(ChatTimeline(messages: messages, isGroup: false, now: date))
        #expect(going.map(\.height) == ended.map(\.height))
        #expect(ChatRowsPlan.make(old: going, new: ended, basis: 0).closesSendRow == false)
        let plan = ChatRowsPlan.make(old: ended, new: closed, basis: 0)
        #expect(plan.closesSendRow && plan.settles)
    }

    /// It would say that there is a picture under the cover.
    @Test func aCoveredMessageShowsNoBar() {
        var hidden = video(1, .sending)
        hidden.isCovered = true
        #expect(statuses([hidden]) == [.delivery(.sending)])
    }

    /// The shorter row shows at once, whatever the finger does.
    @Test func aCoverTakesTheBarAtOnce() throws {
        let fonts = ChatFonts(category: .large)
        let sending = try row([video(1, .sending)], fonts: fonts)
        let covered = sending.coveredInPlace()
        #expect(covered.footerBar == nil && covered.footerSpoken == nil && !covered.footerIsSendRow)
        var hidden = video(1, .sending)
        hidden.isCovered = true
        let measured = try row([hidden], fonts: fonts)
        for old in [sending, covered] {
            #expect(!ChatRowsPlan.make(old: [old], new: [measured], basis: 0).closesSendRow)
        }
    }

    /// In a row that is there already it changes in place.
    @Test func sentGlidesInWhereThereWasNoLine() throws {
        let fonts = ChatFonts(category: .large)
        func plan(_ old: ChatMessage, _ new: ChatMessage) throws -> ChatRowsPlan {
            ChatRowsPlan.make(old: [try row([old], fonts: fonts)], new: [try row([new], fonts: fonts)], basis: 0)
        }
        #expect(try plan(text(1, .sending), text(1, .sent)).lineArrives)
        #expect(try !plan(text(1, .sent), text(1, .delivered)).lineArrives)
        #expect(try !plan(video(1, .sending), video(1, .sent)).lineArrives)
    }

    @Test func onlyARowWithNothingToSayWaitsToClose() throws {
        let fonts = ChatFonts(category: .large)
        func rows(_ messages: [ChatMessage]) -> [ChatRowLayout] {
            ChatMeasurer.measure(ChatTimeline(messages: messages, isGroup: false, now: date).rows, width: 390, isGroup: false, fonts: fonts)
        }
        let old = rows([video(1, .sending), text(2, .sending)])
        #expect(ChatRowsPlan.make(old: old, new: rows([video(1, .sent), text(2, .sending)]), basis: 0).closesSendRow)
        #expect(!ChatRowsPlan.make(old: old, new: rows([video(1, .waitingForAccept), text(2, .waitingForAccept)]), basis: 0).closesSendRow)
        #expect(!ChatRowsPlan.make(old: old, new: rows([video(1, .failed), text(2, .sending)]), basis: 0).closesSendRow)
    }

    /// "Sent" is as tall as the bar: a cell kept off screen still has to be told.
    @Test func aBarThatGoesReachesTheCellsKeptOffScreen() throws {
        let fonts = ChatFonts(category: .large)
        let sending = try row([video(1, .sending)], fonts: fonts), sent = try row([video(1, .sent)], fonts: fonts)
        #expect(ChatRowsPlan.make(old: [sending], new: [sent], basis: 0).changedInPlace == [0])
        #expect(ChatRowsPlan.make(old: [sending], new: [sending], basis: 0).changedInPlace.isEmpty)
        // "Waiting to send" too, as tall as what follows it.
        let photos = [video(1, .sending), video(2, .sending)]
        func rows(_ messages: [ChatMessage]) -> [ChatRowLayout] {
            ChatMeasurer.measure(ChatTimeline(messages: messages, isGroup: false, now: date).rows, width: 390, isGroup: false, fonts: fonts)
        }
        let last = rows(photos).count - 1
        #expect(ChatRowsPlan.make(old: rows(photos), new: rows([video(1, .sent), video(2, .sent)]), basis: 0).changedInPlace.contains(last))
    }

    @Test func aRowThatClosesIsKnownWhateverElseCame() throws {
        let fonts = ChatFonts(category: .large)
        func rows(_ messages: [ChatMessage]) -> [ChatRowLayout] {
            ChatMeasurer.measure(ChatTimeline(messages: messages, isGroup: false, now: date).rows, width: 390, isGroup: false, fonts: fonts)
        }
        let old = rows([video(1, .sending), text(2, .sending)])
        #expect(ChatRowsPlan.make(old: old, new: rows([video(1, .sent), text(2, .sent), text(3, .sending)]), basis: 0).closesSendRow)
        #expect(!ChatRowsPlan.make(old: old, new: rows([video(1, .sending), text(2, .sending), text(3, .sending)]), basis: 0).closesSendRow)
    }

    /// Held for an accept, or behind another again.
    @Test(arguments: [ChatDelivery.waitingForAccept, .failed, .sent])
    func theBarFillsOnlyForAMessageThatLeft(delivery: ChatDelivery) throws {
        let fonts = ChatFonts(category: .large)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 500))
        let cell = ChatMessageCell(frame: CGRect(x: 0, y: 0, width: 390, height: 400))
        window.addSubview(cell)
        window.isHidden = false
        defer { withExtendedLifetime(window) {} }
        cell.configure(try row([video(1, .sending)], fonts: fonts), fonts: fonts, pictures: ChatPictures(), media: .empty)
        cell.configure(try row([video(1, delivery)], fonts: fonts), fonts: fonts, pictures: ChatPictures(), media: .empty)
        #expect(cell.sendingBarForTest?.progress == (delivery == .sent ? 1 : 0))
    }

    @Test(arguments: [UIContentSizeCategory.large, .accessibilityExtraExtraExtraLarge])
    func theRowIsAsTallAsDelivered(size: UIContentSizeCategory) throws {
        let fonts = ChatFonts(category: size)
        let sending = try row([video(1, .sending)], fonts: fonts), sent = try row([video(1, .sent)], fonts: fonts)
        #expect(sending.height == sent.height)
        #expect(sending.media == sent.media)
        let bar = try #require(sending.footerBar), media = try #require(sending.media)
        #expect(bar.minX == media.minX && bar.width == media.width && bar.minY > media.maxY)
        #expect(bar.height == CGFloat(FixedChoices.messagesSendingBarHeight))
        #expect(sending.footerSpoken == "Sending" && sending.footerText == nil && sent.footerBar == nil)
    }

    @Test func theBarFollowsTheTransferAndGivesWay() throws {
        let fonts = ChatFonts(category: .large)
        let sending = try row([video(1, .sending)], fonts: fonts), sent = try row([video(1, .sent)], fonts: fonts)
        var fraction: Double? = 0.3
        let media = ChatMediaContext(pictures: ChatMediaPictures(), stackTop: { _ in 0 }, transfer: { _ in fraction })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 500))
        let cell = ChatMessageCell(frame: CGRect(x: 0, y: 0, width: 390, height: sending.height))
        window.addSubview(cell)
        window.isHidden = false
        defer { withExtendedLifetime(window) {} }
        cell.configure(sending, fonts: fonts, pictures: ChatPictures(), media: media)
        let bar = try #require(cell.sendingBarForTest)
        #expect(bar.alpha == 1 && bar.progress == 0.3)
        cell.setTransfer(0.6)
        #expect(bar.progress == 0.6)
        // No tick (a try that waits, or the engine told of nothing): it stays where it was.
        cell.setTransfer(nil)
        #expect(bar.progress == 0.6)
        fraction = nil
        cell.configure(sending, fonts: fonts, pictures: ChatPictures(), media: media)
        #expect(bar.progress == 0.6 && bar.alpha == 1)
        cell.configure(sent, fonts: fonts, pictures: ChatPictures(), media: media)
        #expect(bar.progress == 1, "it fills once the server has the message")
        cell.prepareForReuse()
        #expect(bar.alpha == 0 && bar.progress == 0)
    }

    /// As after a relaunch or a Retry: the message says that its items are up.
    @Test func theBarStandsNearItsEndOnceEveryItemIsUp() throws {
        let fonts = ChatFonts(category: .large)
        var up = video(1, .sending)
        up.itemsAreUp = true
        let cell = ChatMessageCell(frame: CGRect(x: 0, y: 0, width: 390, height: 400))
        cell.configure(try row([up], fonts: fonts), fonts: fonts, pictures: ChatPictures(), media: .empty)
        #expect(cell.sendingBarForTest?.progress == FixedChoices.messagesUploadedShare)
        // Covered: gone at once.
        up.isCovered = true
        cell.configure(try row([up], fonts: fonts), fonts: fonts, pictures: ChatPictures(), media: .empty)
        #expect(cell.sendingBarForTest?.alpha == 0)
    }

    /// In either order the row shows the bar or says how the send ended, never nothing.
    @Test func neverARowWithoutABarOrAWord() throws {
        let fonts = ChatFonts(category: .large)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 500))
        window.isHidden = false
        defer { withExtendedLifetime(window) {} }
        let last = FixedChoices.messagesUploadedShare
        // Each step: what the message says, and what its progress says at that moment.
        let ways: [[(ChatDelivery, Double?)]] = [
            [(.sending, 0), (.sending, 0.5), (.sending, last), (.sent, last), (.delivered, last)],
            [(.sending, 0.5), (.sending, nil), (.sent, nil), (.delivered, nil)],
            [(.sending, 0.5), (.failed, 0.5), (.failed, nil), (.sending, nil), (.sending, 0), (.sent, last)],
            [(.sending, nil), (.sending, 0), (.failed, 0)],
        ]
        for (index, way) in ways.enumerated() {
            let cell = ChatMessageCell(frame: CGRect(x: 0, y: 0, width: 390, height: 400))
            window.addSubview(cell)
            for (step, (delivery, fraction)) in way.enumerated() {
                let media = ChatMediaContext(pictures: ChatMediaPictures(), stackTop: { _ in 0 }, transfer: { _ in fraction })
                let layout = try row([video(1, delivery)], fonts: fonts)
                cell.configure(layout, fonts: fonts, pictures: ChatPictures(), media: media)
                cell.setTransfer(fraction)
                let bar = try #require(cell.sendingBarForTest)
                if delivery == .sending {
                    #expect(bar.alpha == 1 && !bar.isHidden && bar.frame.width > 0, "way \(index), step \(step): the bar stands")
                } else {
                    #expect(layout.footerText?.isEmpty == false && layout.footer != nil, "way \(index), step \(step): the word stands")
                }
            }
            cell.removeFromSuperview()
        }
    }

    /// It stands where the bar ran, so it comes only once the bar is full and going.
    @Test func theWordWaitsForTheBar() throws {
        let fonts = ChatFonts(category: .large), window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.isHidden = false
        defer { window.isHidden = true }
        let media = ChatMediaContext(pictures: ChatMediaPictures(), stackTop: { _ in 0 }, transfer: { _ in 0.9 })
        let sending = try row([video(1, .sending)], fonts: fonts), sent = try row([video(1, .sent)], fonts: fonts)
        let cell = ChatMessageCell(frame: CGRect(x: 0, y: 0, width: 390, height: sending.height))
        window.addSubview(cell)
        func waits(_ view: UIView) -> [CAAnimation] {
            (view.layer.animation(forKey: ChatMessageCell.wordComes).map { [$0] } ?? []) + view.subviews.flatMap(waits)
        }
        cell.configure(sending, fonts: fonts, pictures: ChatPictures(), media: media)
        #expect(waits(cell).isEmpty)
        cell.configure(sent, fonts: fonts, pictures: ChatPictures(), media: media)
        let come = try #require(waits(cell).first)
        #expect(come.beginTime > CACurrentMediaTime() && come.fillMode == .backwards)
        cell.configure(try row([text(2, .sent)], fonts: fonts), fonts: fonts, pictures: ChatPictures(), media: media)
        #expect(waits(cell).isEmpty)
    }

    @Test func aFailedSendShowsNoFullBar() throws {
        let fonts = ChatFonts(category: .large)
        let media = ChatMediaContext(pictures: ChatMediaPictures(), stackTop: { _ in 0 }, transfer: { _ in 0.5 })
        let sending = try row([video(1, .sending)], fonts: fonts), failed = try row([video(1, .failed)], fonts: fonts)
        let cell = ChatMessageCell(frame: CGRect(x: 0, y: 0, width: 390, height: sending.height))
        cell.configure(sending, fonts: fonts, pictures: ChatPictures(), media: media)
        cell.configure(failed, fonts: fonts, pictures: ChatPictures(), media: media)
        #expect(cell.sendingBarForTest?.alpha == 0 && cell.sendingBarForTest?.progress == 0)
    }
}
#endif
