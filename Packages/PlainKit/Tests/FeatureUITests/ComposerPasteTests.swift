#if os(iOS)
import BrowserCore
import Foundation
import ImageIO
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import FeatureUI

/// Paste in the chat's composer (docs/ui-reference.md, "Photos, videos and files in Messages"):
/// a photo on the pasteboard is offered by Paste and joins the tray as a picked one does, several
/// at once too; words beside it go into the field; a field that takes words only ignores it. Each
/// test has a pasteboard of its own, so none reads or replaces the simulator's.
@MainActor
@Suite(.serialized) struct ComposerPasteTests {
    // MARK: What is pasted

    private static func png(_ width: Int = 40, _ height: Int = 30) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).pngData { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    private static func gif() throws -> Data {
        let out = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(out, UTType.gif.identifier as CFString, 2, nil))
        for color in [UIColor.red, .blue] {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let frame = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 20), format: format).image { context in
                color.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
            }
            CGImageDestinationAddImage(destination, try #require(frame.cgImage), [
                kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.2],
            ] as CFDictionary)
        }
        #expect(CGImageDestinationFinalize(destination))
        return out as Data
    }

    private nonisolated static func provider(_ data: Data, _ type: UTType) -> sending NSItemProvider {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: type.identifier, visibility: .all) { done in
            done(data, nil)
            return nil
        }
        return provider
    }

    private static func remove(_ drafts: [ChatAttachmentDraft]) {
        for draft in drafts { try? FileManager.default.removeItem(at: draft.file.deletingLastPathComponent()) }
    }

    /// The tray opens on the render server: the keyboard may come up in the same moment (a paste, a
    /// drop), and a SwiftUI animation held the composer under it until both had ended.
    @Test func theTrayOpensAsACoreAnimationSpring() {
        let composer = ChatComposerView(), window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        composer.translatesAutoresizingMaskIntoConstraints = false
        window.addSubview(composer)
        NSLayoutConstraint.activate([
            composer.leadingAnchor.constraint(equalTo: window.leadingAnchor), composer.trailingAnchor.constraint(equalTo: window.trailingAnchor),
            composer.bottomAnchor.constraint(equalTo: window.bottomAnchor),
        ])
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        let before = composer.frame.height
        composer.addAttachments([Self.place()])
        #expect(composer.frame.height > before)
        let moves = (composer.layer.animationKeys() ?? []).compactMap { composer.layer.animation(forKey: $0) }
        #expect(moves.contains { $0 is CASpringAnimation })
    }

    /// What `take` hands over, in the places' order, once every item came or was left out.
    private func take(_ providers: [NSItemProvider], limit: Int) async -> (drafts: [ChatAttachmentDraft], refused: String?) {
        let picking = ChatAttachmentPicking()
        defer { withExtendedLifetime(picking) {} }
        var order: [UUID] = []
        var read: [UUID: ChatAttachmentDraft] = [:]
        var out = 0
        var refused: String?
        picking.onPlaces = { order = $0.map(\.id) }
        picking.onRead = { draft, _ in read[draft.id] = draft }
        picking.onLeftOut = { _ in out += 1 }
        picking.onRefused = { refused = $0 }
        picking.take(providers, limit: limit, source: "paste")
        for _ in 0 ..< 400 where read.count + out < order.count { try? await Task.sleep(for: .milliseconds(25)) }
        return (order.compactMap { read[$0] }, refused)
    }

    // MARK: The handler

    @Test func aPhotoBecomesADraftAsAPickedOneDoes() async throws {
        let draft = try await ChatAttachmentPicking.mediaDraft(from: Self.provider(Self.png(40, 30), .png))
        defer { Self.remove([draft]) }
        #expect(draft.kind == .photo)
        #expect(draft.typeIdentifier == UTType.png.identifier)
        #expect(abs((draft.aspect ?? 0) - 40.0 / 30.0) < 0.01)
        #expect(draft.thumb != nil && draft.byteSize > 0)
        #expect(draft.file.path.hasPrefix(ChatAttachmentPicking.folder.path), "a copy of Plain's own, as a picked photo's")
        #expect(FileManager.default.fileExists(atPath: draft.file.path))
    }

    @Test func severalPhotosKeepTheirOrder() async throws {
        let providers = [Self.provider(Self.png(10, 20), .png), Self.provider(Self.png(30, 10), .png), Self.provider(Self.png(20, 20), .png)]
        let made = await take(providers, limit: 10)
        defer { Self.remove(made.drafts) }
        #expect(made.refused == nil)
        #expect(made.drafts.map { ($0.aspect ?? 0) < 1 ? "tall" : ($0.aspect ?? 0) > 1 ? "wide" : "square" } == ["tall", "wide", "square"])
    }

    /// A pick can wait in a tray for days; only copies of a run that is over are cleared.
    @Test func aPickThatWaitsKeepsItsFile() {
        let now = Date(), day = 86_400.0
        func goes(_ made: Double, _ firstPick: Double) -> Bool {
            ChatAttachmentPicking.isLeftOver(now - made * day, now: now, firstPick: now - firstPick * day)
        }
        #expect(!goes(2, 3), "picked in this run")
        #expect(goes(2, 1) && !goes(0.5, 0.1), "from an earlier run: after a day")
    }

    @Test func aGIFIsKeptAsPasted() async throws {
        let draft = try await ChatAttachmentPicking.mediaDraft(from: Self.provider(try Self.gif(), .gif))
        defer { Self.remove([draft]) }
        #expect(draft.kind == .photo)
        #expect(draft.typeIdentifier == UTType.gif.identifier)
        #expect(try Data(contentsOf: draft.file) == Self.gif(), "the file is the pasted one, its frames kept")
    }

    @Test func aLargePhotoGetsASmallPicture() async throws {
        let data = Self.png(4200, 3000)
        let draft = try await ChatAttachmentPicking.mediaDraft(from: Self.provider(data, .png))
        defer { Self.remove([draft]) }
        let small = try #require(draft.thumb.flatMap { UIImage(data: $0) })
        #expect(max(small.size.width * small.scale, small.size.height * small.scale) <= CGFloat(FixedChoices.messagesTrayPixels), "the tray's picture, not the photo")
        #expect(draft.byteSize == Int64(data.count), "the photo itself is kept whole for the engine to size")
    }

    @Test func moreThanTheMessageHoldsIsCutWithTheLine() async throws {
        let providers = (0 ..< 4).map { _ in Self.provider(Self.png(), .png) }
        let made = await take(providers, limit: 2)
        defer { Self.remove(made.drafts) }
        #expect(made.drafts.count == 2)
        #expect(made.refused == MessagesWording.tooMany)

        let none = await take(providers, limit: 0)
        #expect(none.drafts.isEmpty)
        #expect(none.refused == MessagesWording.tooMany)
    }

    @Test func whatCanNotBeReadIsLeftOutWithTheLine() async throws {
        let broken = Self.provider(Data("not a picture".utf8), .png)
        let made = await take([broken, Self.provider(Self.png(), .png)], limit: 10)
        defer { Self.remove(made.drafts) }
        #expect(made.drafts.count == 1, "the good one still attaches")
        #expect(made.refused == MessagesWording.couldNotRead)
    }

    /// A picture whose provider hands it over only when the test says so.
    private final class Held: @unchecked Sendable {
        let provider = NSItemProvider()
        private let asked = AsyncStream<@Sendable (Data?, (any Error)?) -> Void>.makeStream()

        init(_ type: UTType = .png) {
            provider.registerDataRepresentation(forTypeIdentifier: type.identifier, visibility: .all) { [asked] done in
                asked.continuation.yield(done)
                return Progress(totalUnitCount: 1)
            }
        }

        /// Returns once it is asked for, with the way to hand it over.
        func whenAsked() async -> (@Sendable (Data?, (any Error)?) -> Void)? {
            for await done in asked.stream { return done }
            return nil
        }
    }

    /// Every item has its place before any is read, in the order picked. The second is here first
    /// and waits in its own place; Send, tapped three times meanwhile, goes once, with both.
    @Test(.timeLimit(.minutes(1))) func itemsHaveTheirPlacesAtOnceAndSendWaitsForThem() async throws {
        let composer = ChatComposerView(frame: CGRect(x: 0, y: 0, width: 390, height: 120))
        let picking = ChatAttachmentPicking()
        defer { withExtendedLifetime(picking) {} }
        let first = Held(), second = Held()
        let (came, come) = AsyncStream<UUID>.makeStream()
        var sends: [[ChatAttachmentDraft]] = []
        composer.onSendAttachments = { _, drafts in sends.append(drafts) }
        picking.onPlaces = { composer.addAttachments($0) }
        picking.onRead = {
            composer.fillAttachment($0, picture: $1)
            come.yield($0.id)
        }
        picking.onLeftOut = { come.yield($0) }
        picking.take([first.provider, second.provider], limit: 10, source: "paste")
        let places = composer.attachments
        #expect(places.count == 2 && places.allSatisfy(\.isReading), "in the same turn as the pick")
        for _ in 0 ..< 3 { composer.send() }
        #expect(sends.isEmpty && composer.sendsWhenRead)

        var arrivals = came.makeAsyncIterator()
        let giveSecond = try #require(await second.whenAsked())
        giveSecond(Self.png(30, 10), nil)
        #expect(await arrivals.next() == places[1].id)
        #expect(composer.attachments.map(\.id) == places.map(\.id) && composer.attachments.map(\.isReading) == [true, false])
        #expect(sends.isEmpty && composer.sendsWhenRead)
        let giveFirst = try #require(await first.whenAsked())
        giveFirst(Self.png(10, 20), nil)
        #expect(await arrivals.next() == places[0].id)

        let went = try #require(sends.first)
        defer { Self.remove(went) }
        #expect(sends.count == 1 && went.map(\.id) == places.map(\.id) && !went.contains(where: \.isReading))
        #expect((went[0].aspect ?? 0) < 1 && (went[1].aspect ?? 0) > 1)
        #expect(went.allSatisfy { composer.trayPicture(of: $0.id) != nil }, "their pictures are ready as they go")
    }

    // MARK: Send tapped while an item is still read

    private static func place(_ kind: ChatAttachmentDraft.Kind = .video) -> ChatAttachmentDraft {
        ChatAttachmentDraft(kind: kind, file: URL(filePath: "/nowhere/\(UUID().uuidString)/reading"), name: "", isReading: true)
    }

    /// A composer whose Send was tapped with a caption and one item still on its way.
    private func waiting(_ places: [ChatAttachmentDraft], sent: @escaping @MainActor () -> Void) -> ChatComposerView {
        let composer = ChatComposerView(frame: CGRect(x: 0, y: 0, width: 390, height: 120))
        composer.onSendAttachments = { _, _ in sent() }
        composer.text = "Caption"
        composer.addAttachments(places)
        composer.send()
        #expect(composer.sendsWhenRead)
        return composer
    }

    /// Send as it is before any tap: lit, in full, with nothing more to say.
    private func isLit(_ composer: ChatComposerView) -> Bool {
        let send = composer.sendButton
        return !composer.sendsWhenRead && !composer.showsTaken && send.isEnabled && send.alpha == 1 && send.transform == .identity
            && send.accessibilityValue == nil
    }

    /// A taken tap shows: Send is held in at full strength, and VoiceOver hears that it waits.
    @Test func aTakenSendIsHeldInAndSaysItWaits() async {
        let composer = waiting([Self.place()]) {}
        #expect(!composer.showsTaken, "a wait too short to notice shows nothing")
        await composer.takenLook?.value
        #expect(composer.showsTaken && composer.sendButton.transform != .identity)
        #expect(composer.sendButton.alpha == 1 && composer.sendButton.isEnabled, "never the look of a button that can't be used")
        #expect(composer.sendButton.accessibilityValue == MessagesWording.waitingToSend)
        // Leaving the chat lets it go.
        composer.endWaitingSend()
        #expect(isLit(composer))
    }

    /// Whatever ends the wait lights Send again in the same step, and nothing goes by itself after:
    /// typing, another item, an item taken off (or one that failed), a reply begun or ended, an
    /// edit, and leaving the chat; before the button is held in and after.
    @Test(arguments: ["typing", "added", "removed", "reply", "reply ended", "editing", "left"], [false, true])
    func whatEndsTheWaitLightsSendAgain(_ change: String, held: Bool) async {
        var sent = 0
        let places = [Self.place(), Self.place(.photo)]
        let composer = waiting(places) { sent += 1 }
        if held { await composer.takenLook?.value }
        #expect(composer.showsTaken == held)
        var kept = places.map(\.id)
        switch change {
        case "typing":
            composer.text = "Caption, and more"
        case "added":
            let more = Self.place(.photo)
            composer.addAttachments([more])
            kept.append(more.id)
        case "removed":
            composer.removeAttachment(places[1].id)
            kept.removeLast()
        case "reply":
            composer.showReply(to: "Ana", text: "Which one?")
        case "reply ended":
            composer.clearContext()
        case "editing":
            composer.showEditing("Caption")
        default:
            composer.endWaitingSend()
        }
        #expect(isLit(composer))
        #expect(composer.attachments.map(\.id) == kept, "what else was there stays")
        #expect(composer.text == (change == "typing" ? "Caption, and more" : "Caption"))
        for id in kept {
            composer.fillAttachment(ChatAttachmentDraft(id: id, kind: .photo, file: URL(filePath: "/nowhere/photo.jpg"), name: "photo.jpg"), picture: nil)
        }
        #expect(sent == 0)
        if change == "editing" { composer.clearContext() }
        composer.send()
        #expect(sent == 1)
    }

    /// Send waits for a link's card, and a photo is picked meanwhile: the card's tap is over, so
    /// the words never go without the photo.
    @Test(.timeLimit(.minutes(1))) func anItemEndsASendThatWaitsForACard() async throws {
        let composer = ChatComposerView(frame: CGRect(x: 0, y: 0, width: 390, height: 120))
        let (open, opened) = AsyncStream<Void>.makeStream()
        composer.cardProvider = { _, _ in
            for await _ in open { break }
            return nil
        }
        var sent = 0
        composer.onSend = { _, _ in sent += 1 }
        composer.onSendAttachments = { _, _ in sent += 1 }
        composer.text = "https://example.com/a"
        composer.send()
        let wait = try #require(composer.sendWait)
        composer.addAttachments([Self.place(.photo)])
        #expect(composer.sendWait == nil && wait.isCancelled)
        opened.finish()
        await wait.value
        #expect(sent == 0 && composer.text == "https://example.com/a" && composer.attachments.count == 1)
    }

    private nonisolated static func comesToNothing(_ held: Held, _ load: PickLoad) async -> Bool {
        (try? await ChatAttachmentPicking.mediaDraft(from: held.provider, load: load)) == nil
    }

    /// Taken off while its picture is on the way: what still comes is not kept, and the tray and
    /// the person hear nothing of it.
    @Test(.timeLimit(.minutes(1))) func anItemWhosePlaceWentIsDropped() async throws {
        // As the picker reads it: nothing comes back, and no folder of it stays.
        let held = Held()
        let load = PickLoad()
        let reading = Task { await Self.comesToNothing(held, load) }
        let done = try #require(await held.whenAsked())
        load.cancel()
        done(Self.png(77, 33), nil)
        #expect(await reading.value)
        let folder = ChatAttachmentPicking.folder
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        #expect(!names.contains { name in
            let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.appending(path: name).path)) ?? []
            return files.contains { UIImage(contentsOfFile: folder.appending(path: name).appending(path: $0).path)?.size == CGSize(width: 77, height: 33) }
        })

        // And by the picker: one the tray had no room for, beside one it took.
        let picking = ChatAttachmentPicking()
        defer { withExtendedLifetime(picking) {} }
        let (came, come) = AsyncStream<UUID>.makeStream()
        var places: [UUID] = []
        var said = false
        picking.onPlaces = {
            places = $0.map(\.id)
            picking.cancel(places[0])
        }
        picking.onRead = { draft, _ in
            Self.remove([draft])
            come.yield(draft.id)
        }
        picking.onLeftOut = { come.yield($0) }
        picking.onRefused = { _ in said = true }
        picking.take([Self.provider(Self.png(77, 33), .png), Self.provider(Self.png(), .png)], limit: 10, source: "paste")
        var arrivals = came.makeAsyncIterator()
        #expect(await arrivals.next() == places[1])
        #expect(!said)
    }

    @Test func otherKindsAndNothingDoNothing() async throws {
        let text = NSItemProvider(object: "Hello" as NSString)
        let pdf = Self.provider(Data("%PDF-1.4".utf8), .pdf)
        #expect(!ChatAttachmentPicking.isMedia(text))
        #expect(!ChatAttachmentPicking.isMedia(pdf))
        #expect(ChatAttachmentPicking.isMedia(Self.provider(Self.png(), .png)))
        for providers in [[text, pdf], []] {
            let made = await take(providers, limit: 10)
            #expect(made.drafts.isEmpty && made.refused == nil)
        }
    }

    @Test func wordsBesidePhotosAreRead() async throws {
        let words = await ChatAttachmentPicking.words(from: [
            NSItemProvider(object: "Look at this" as NSString), NSItemProvider(object: URL(string: "https://example.com/a")! as NSURL),
        ])
        #expect(words == "Look at this\nhttps://example.com/a")
        let wide = NSItemProvider()
        wide.registerDataRepresentation(forTypeIdentifier: UTType.utf16ExternalPlainText.identifier, visibility: .all) { done in
            done("Wide words".data(using: .utf16), nil)
            return nil
        }
        #expect(await ChatAttachmentPicking.words(from: [wide]) == "Wide words")
        #expect(await ChatAttachmentPicking.words(from: []) == "")
    }

    // MARK: The field

    private func composer(on pasteboard: UIPasteboard) -> (ChatComposerView, UIWindow) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 300))
        let composer = ChatComposerView(frame: CGRect(x: 0, y: 0, width: 390, height: 60))
        composer.textView.pasteboard = pasteboard
        window.addSubview(composer)
        window.makeKeyAndVisible()
        return (composer, window)
    }

    @Test func pasteIsOfferedForAPhotoAndHandsItOver() async throws {
        let pasteboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        pasteboard.itemProviders = [Self.provider(Self.png(), .png), Self.provider(Self.png(), .png)]
        let (composer, window) = composer(on: pasteboard)
        defer { window.isHidden = true }
        var pasted: [(count: Int, source: String)] = []
        composer.onMedia = { providers, source in pasted.append((providers.count, source)) }
        let view = composer.textView
        #expect(pasteboard.holdsMedia)
        #expect(view.canPerformAction(#selector(UIResponderStandardEditActions.paste(_:)), withSender: nil), "Paste shows for a photo alone")
        view.paste(nil)
        #expect(pasted.count == 1 && pasted.first?.count == 2 && pasted.first?.source == "paste")
        #expect(composer.text.isEmpty, "a photo adds no words")
    }

    /// The providers are handed over as `paste(_:)` hands the pasteboard's (a private
    /// pasteboard's own text provider answers only after many seconds in a test host; the real
    /// pasteboard's is pasted end to end in `MessagesPasteTests`).
    @Test func wordsBesideAPhotoGoIntoTheField() async throws {
        let (composer, window) = composer(on: .withUniqueName())
        defer {
            window.isHidden = true
            UIPasteboard.remove(withName: composer.textView.pasteboard.name)
        }
        var media = 0
        var typed: [String] = []
        composer.onMedia = { providers, _ in media += providers.count }
        composer.onTextChange = { typed.append($0) }
        composer.text = "Hi "
        composer.textView.selectedRange = NSRange(location: 3, length: 0)
        composer.textView.take([
            NSItemProvider(object: "From the top" as NSString), Self.provider(Self.png(), .png),
            NSItemProvider(object: URL(string: "https://example.com/a")! as NSURL),
        ])
        #expect(media == 1, "the photo goes to the tray")
        for _ in 0 ..< 400 where composer.text == "Hi " { try? await Task.sleep(for: .milliseconds(25)) }
        #expect(composer.text == "Hi From the top\nhttps://example.com/a", "the words go into the field, where the caret was")
        #expect(typed.last == composer.text, "and count as typed (the draft is saved)")
    }

    @Test func wordsForAMessageThatWentAreDropped() async throws {
        let pasteboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        pasteboard.itemProviders = [NSItemProvider(object: "Late words" as NSString), Self.provider(Self.png(), .png)]
        let (composer, window) = composer(on: pasteboard)
        defer { window.isHidden = true }
        composer.onMedia = { _, _ in }
        let pasted = { [NSItemProvider(object: "Late words" as NSString), Self.provider(Self.png(), .png)] }
        composer.textView.take(pasted())
        // The message goes before the words are read.
        composer.reset()
        try? await Task.sleep(for: .milliseconds(500))
        #expect(composer.text.isEmpty, "the next message does not get them")

        // An edit begun before they are read does not get them either, even once it is cancelled;
        // two pastes still being read are both dropped.
        composer.textView.take(pasted())
        composer.textView.take(pasted())
        composer.showEditing("Old words")
        composer.clearContext()
        try? await Task.sleep(for: .milliseconds(500))
        #expect(composer.text.isEmpty)

        // Text changed since the paste: the words are not put where the caret went.
        composer.textView.take(pasted())
        composer.text = "Typed meanwhile"
        composer.textView.selectedRange = NSRange(location: 0, length: 5)
        try? await Task.sleep(for: .milliseconds(500))
        #expect(composer.text == "Typed meanwhile")
    }

    @Test func aFieldThatTakesWordsOnlyIgnoresAPhoto() async throws {
        let pasteboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        pasteboard.itemProviders = [Self.provider(Self.png(), .png)]
        let (composer, window) = composer(on: pasteboard)
        defer { window.isHidden = true }
        var media = 0
        let view = composer.textView
        let paste = #selector(UIResponderStandardEditActions.paste(_:))
        // The text view's own answer, which the general pasteboard decides: what a plain field says.
        let plain = UITextView().canPerformAction(paste, withSender: nil)

        // No one takes photos (a words-only surface).
        #expect(!composer.takesMedia)
        #expect(view.canPerformAction(paste, withSender: nil) == plain)

        composer.onMedia = { providers, _ in media += providers.count }
        #expect(composer.takesMedia)
        // An edit changes words only.
        composer.showEditing("Old words")
        #expect(!composer.takesMedia)
        #expect(view.canPerformAction(paste, withSender: nil) == plain)
        composer.clearContext()
        #expect(view.canPerformAction(paste, withSender: nil))
        // A read-only chat takes nothing.
        composer.setReadOnly(true, reason: nil)
        #expect(!composer.takesMedia)
        #expect(!view.canPerformAction(paste, withSender: nil))
        #expect(media == 0)
    }

    @Test func wordsAloneStayTheTextSystems() async throws {
        let pasteboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        pasteboard.string = "Only words"
        let (composer, window) = composer(on: pasteboard)
        defer { window.isHidden = true }
        var media = 0
        composer.onMedia = { providers, _ in media += providers.count }
        #expect(!pasteboard.holdsMedia)
        composer.textView.paste(nil)
        #expect(media == 0, "nothing for the tray")
    }

    @Test func pastedPhotosJoinTheTrayAndSend() async throws {
        let draft = try await ChatAttachmentPicking.mediaDraft(from: Self.provider(Self.png(), .png))
        defer { Self.remove([draft]) }
        let composer = ChatComposerView(frame: CGRect(x: 0, y: 0, width: 390, height: 60))
        var sent: [(String, Int)] = []
        composer.onSendAttachments = { message, drafts in sent.append((message.text, drafts.count)) }
        composer.addAttachments([draft])
        #expect(composer.attachments.count == 1)
        #expect(composer.mediaSlotsLeft == FixedChoices.messagesMaxMediaItems - 1)
        composer.text = "Caption"
        let view = composer.textView
        let send = try #require(view.keyCommands?.first { $0.input == "\r" && $0.modifierFlags == [] })
        view.perform(try #require(send.action), with: send)
        #expect(sent.count == 1 && sent.first?.0 == "Caption" && sent.first?.1 == 1)
    }
}
#endif
