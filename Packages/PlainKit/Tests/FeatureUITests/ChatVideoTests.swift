#if os(iOS)
import AVFoundation
import BrowserCore
import Foundation
import ImageIO
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import FeatureUI

/// Videos in a chat (owner, 2026-12-22: "I just shared a video in plain and it doesn't play"): a
/// pick from Files is what its content says, the user's own plays while it goes, and a video whose
/// file moved or went never leaves a black page.
@MainActor
@Suite(.serialized) struct ChatVideoTests: ChatGalleryTestSupport {
    final class Folder {
        let url = FileManager.default.temporaryDirectory.appending(path: "chat-video-\(UUID().uuidString)", directoryHint: .isDirectory)
        init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        deinit { try? FileManager.default.removeItem(at: url) }

        func write(_ name: String, _ data: Data) throws -> URL {
            let file = url.appending(path: name)
            try data.write(to: file)
            return file
        }

        func copy(_ source: URL?, as name: String) throws -> URL {
            let file = url.appending(path: name)
            try FileManager.default.copyItem(at: #require(source), to: file)
            return file
        }

        func picture(_ name: String, _ type: UTType, frames: Int = 1) throws -> URL {
            let file = url.appending(path: name)
            let destination = try #require(CGImageDestinationCreateWithURL(file as CFURL, type.identifier as CFString, frames, nil))
            for _ in 0..<frames {
                let image = UIGraphicsImageRenderer(size: CGSize(width: 30, height: 20)).image { $0.fill(CGRect(x: 0, y: 0, width: 30, height: 20)) }
                CGImageDestinationAddImage(destination, try #require(image.cgImage), nil)
            }
            #expect(CGImageDestinationFinalize(destination))
            return file
        }

        /// A movie file with sound and no picture.
        func soundOnly(_ name: String) throws -> URL {
            let file = url.appending(path: name)
            let writer = try AVAssetWriter(outputURL: file, fileType: .mov)
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
            ])
            writer.add(input)
            #expect(writer.startWriting())
            writer.startSession(atSourceTime: .zero)
            input.markAsFinished()
            writer.endSession(atSourceTime: CMTime(value: 1, timescale: 1))
            let done = DispatchSemaphore(value: 0)
            writer.finishWriting { done.signal() }
            done.wait()
            return file
        }

        /// A file of `bytes`, none of them written.
        func hollow(_ name: String, bytes: UInt64) throws -> URL {
            let file = try write(name, Data())
            let handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: bytes)
            try handle.close()
            return file
        }
    }

    // MARK: Picks from Files

    private func drafts(ofFiles urls: [URL]) async -> (drafts: [ChatAttachmentDraft], refused: String?) {
        var drafts: [ChatAttachmentDraft] = []
        var refused: String?
        for url in urls {
            do throws(PickRefusal) { drafts.append(try await ChatAttachmentPicking.draft(ofFile: url)) } catch { refused = error.line }
        }
        return (drafts, refused)
    }

    /// A video no size could make fit is refused at the pick; hours in a small file go.
    @Test func aVideoThatCanNotFitIsRefusedWhereItIsPicked() throws {
        func video(_ seconds: Double, bytes: Int64) -> ChatAttachmentDraft {
            ChatAttachmentDraft(kind: .video, file: URL(filePath: "/nowhere/film.mp4"), name: "film.mp4", durationSeconds: seconds, byteSize: bytes)
        }
        #expect(throws: PickRefusal(line: MessagesWording.fileTooLarge)) { try ChatAttachmentPicking.sendable(video(3600, bytes: 2_000_000_000)) }
        #expect(throws: Never.self) { try ChatAttachmentPicking.sendable(video(600, bytes: 2_000_000_000)) }
        #expect(throws: Never.self) { try ChatAttachmentPicking.sendable(video(3600, bytes: 50_000_000)) }
    }

    @Test func aPickFromFilesIsWhatItsContentSays() async throws {
        let folder = try Folder()
        let video = await FixtureMedia.video()
        let picks = [
            try folder.copy(video, as: "a.mp4"), try folder.write("words.mp4", Data("only words".utf8)),
            try folder.picture("still.jpg", .jpeg), try folder.copy(video, as: "b.mov"), try folder.picture("moving.gif", .gif, frames: 3),
            try folder.copy(FixtureMedia.document(named: "Doc.pdf"), as: "Doc.pdf"), try folder.copy(FixtureMedia.document(named: "Doc.pdf"), as: "pdf.png"),
            try folder.soundOnly("sound.mov"), try folder.write("clip.mkv", Data([0x1A, 0x45, 0xDF, 0xA3])),
        ]
        let made = await drafts(ofFiles: picks)
        defer { ChatAttachmentPicking.discard(made.drafts) }
        #expect(made.refused == nil)
        #expect(made.drafts.map(\.kind) == [.video, .file, .photo, .video, .file, .file, .file, .file, .file])
        #expect(made.drafts.map(\.name) == ["a.mp4", "words.mp4", "still.jpg", "b.mov", "moving.gif", "Doc.pdf", "pdf.png", "sound.mov", "clip.mkv"])
        let first = try #require(made.drafts.first)
        #expect(first.thumb != nil && (first.durationSeconds ?? 0) > 5 && abs((first.aspect ?? 0) - 16.0 / 9) < 0.01)
    }

    /// The server's size holds for what goes as it is; a video is made smaller first.
    @Test func onlyAFileThatGoesAsItIsMeetsTheSizeLimit() async throws {
        let folder = try Folder()
        let big = UInt64(FixedChoices.messagesVideoMaxBytes) + 1
        let video = try folder.copy(await FixtureMedia.video(), as: "big.mp4")
        let handle = try FileHandle(forWritingTo: video)
        // Free space at its end (a `free` atom's reader stops at the last whole atom).
        let end = try handle.seekToEnd()
        var atom = UInt32(big).bigEndian
        try handle.write(contentsOf: withUnsafeBytes(of: &atom) { Data($0) } + Data("free".utf8))
        try handle.truncate(atOffset: end + big)
        try handle.close()
        let picks = [video, try folder.hollow("disk.bin", bytes: big), try folder.hollow("broken.mp4", bytes: big)]
        let made = await drafts(ofFiles: picks)
        defer { ChatAttachmentPicking.discard(made.drafts) }
        #expect(made.drafts.map(\.name) == ["big.mp4"] && made.drafts.first?.kind == .video)
        #expect(made.refused == MessagesWording.fileTooLarge)
    }

    /// A video that went as a file is found again on the other side; a document is not.
    @Test func aVideoSentAsAFileShowsInTheViewer() async throws {
        let id = UUID()
        let video = await ChatFile(name: "film.mp4", mimeType: "video/mp4", byteSize: 1, file: FixtureMedia.video()).shown(in: id)
        #expect(video?.kind == .video && video?.id == "\(id.uuidString)/0")
        #expect(await ChatFile(name: "Doc.pdf", mimeType: "application/pdf", byteSize: 1, file: FixtureMedia.document(named: "Doc.pdf")).shown(in: id) == nil)
    }

    // MARK: The × of a send

    private func sending(_ media: [ChatMedia]) -> ChatMediaView {
        var message = ChatMessage(
            id: UUID(), sender: ChatPerson(id: UUID(), name: "You", handle: "me"), isOwn: true, text: "", date: Date(), delivery: .sending
        )
        message.media = media
        let fonts = ChatFonts(category: .large)
        let layout = ChatMediaLayout(message: message, maxWidth: 300, expanded: false, fonts: fonts)
        let view = ChatMediaView(frame: CGRect(origin: .zero, size: layout.size))
        view.configure(message, layout: layout, fonts: fonts, pictures: ChatMediaPictures(), stackTop: 0, transfer: 0.4)
        view.layoutIfNeeded()
        return view
    }

    @Test func theMiddlePlaysAndOnlyTheCornerCancels() {
        for (kind, aspect) in [(ChatMedia.Kind.video, 16.0 / 9), (.video, 0.5625), (.photo, 0.75), (.photo, 1.5)] {
            let one = ChatMedia(id: "a/0", index: 0, kind: kind, aspect: aspect, durationSeconds: kind == .video ? 754 : nil)
            for media in [[one], [one, ChatMedia(id: "a/1", index: 1, kind: .photo, aspect: 1)]] {
                let view = sending(media)
                let size = view.bounds.size
                #expect(view.part(at: CGPoint(x: size.width / 2, y: size.height / 2)) == .item(0), "\(kind) \(aspect) \(media.count)")
                let disc = view.cancelForTest
                #expect(disc.maxX < size.width / 2 && disc.maxY < size.height / 2 && view.bounds.contains(disc))
                #expect(view.part(at: CGPoint(x: disc.midX, y: disc.midY)) == .cancel)
            }
        }
    }

    /// Three photos opened from their pile while they go up: the × stays over the cards (review A7).
    @Test func theCancelStaysOverThePileAndTheGrid() {
        var message = ChatMessage(
            id: UUID(), sender: ChatPerson(id: UUID(), name: "You", handle: "me"), isOwn: true, text: "", date: Date(), delivery: .sending
        )
        message.media = (0..<3).map { ChatMedia(id: "a/\($0)", index: $0, kind: .photo, aspect: 1) }
        let fonts = ChatFonts(category: .large), pictures = ChatMediaPictures()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        let view = ChatMediaView(frame: .zero)
        window.addSubview(view)
        window.isHidden = false
        defer { withExtendedLifetime(window) {} }
        for expanded in [false, true, false] {
            let layout = ChatMediaLayout(message: message, maxWidth: 300, expanded: expanded, fonts: fonts)
            view.frame.size = layout.size
            view.configure(message, layout: layout, fonts: fonts, pictures: pictures, stackTop: 0, transfer: 0.4)
            view.layoutIfNeeded()
            #expect(view.cancelIsOnTopForTest, "expanded: \(expanded)")
        }
    }

    @Test func aTinyPictureShowsNoCancel() {
        #expect(ChatMediaView.cancelDisc(in: CGRect(x: 0, y: 0, width: 90, height: 60)).isNull)
        #expect(!ChatMediaView.cancelDisc(in: CGRect(x: 0, y: 0, width: 240, height: 135)).isNull)
    }

    /// The picked copy goes once the prepared one is there: the bubble's picture is the same one.
    @Test func thePictureStaysWhenItsFileMoves() async throws {
        let folder = try Folder()
        let pictures = ChatMediaPictures()
        let picked = try folder.picture("picked.jpg", .jpeg), made = try folder.copy(picked, as: "made.jpg")
        var item = ChatMedia(id: "m/0", index: 0, kind: .photo, aspect: 1, file: picked)
        let first = try #require(await withCheckedContinuation { done in pictures.load(item) { done.resume(returning: $0) } })
        item.file = made
        #expect(pictures.cached(item) === first)
        #expect(pictures.decodesStarted == 1)
    }

    /// It goes while the picture is still being made: the other file is read.
    @Test func aPictureWhoseFileWentIsReadFromTheOther() async throws {
        let folder = try Folder()
        let pictures = ChatMediaPictures()
        let made = try folder.picture("made.jpg", .jpeg)
        var item = ChatMedia(id: "m/0", index: 0, kind: .photo, aspect: 1, file: made.deletingLastPathComponent().appending(path: "gone.jpg"))
        var early: UIImage?
        pictures.load(item) { early = $0 }
        item.file = made
        let late = await withCheckedContinuation { done in pictures.load(item) { done.resume(returning: $0) } }
        #expect(late != nil && early === late)
    }

    // MARK: Playing

    private final class Source: MediaViewerSource {
        var now: URL?
        func viewerTile(for item: MediaViewerItem) -> ChatMediaTile? { nil }
        func viewerHide(_ item: MediaViewerItem?) {}
        /// The pages that looked for their file.
        var asked: Set<String> = []
        func viewerFile(for item: MediaViewerItem) -> URL? {
            asked.insert(item.media.id)
            return now
        }
        func viewerSetChrome(visible: Bool) {}
    }

    private func viewer(_ file: URL, source: Source) -> (MediaViewerController, UIWindow) {
        let media = ChatMedia(id: "v/0", index: 0, kind: .video, aspect: 16.0 / 9, file: file, durationSeconds: 10)
        let viewer = MediaViewerController(
            items: [MediaViewerItem(media: media, message: UUID(), sender: "Ana", date: Date())], index: 0, source: source, pictures: ChatMediaPictures()
        )
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = viewer
        window.isHidden = false
        window.layoutIfNeeded()
        return (viewer, window)
    }

    private func page(_ viewer: MediaViewerController) throws -> MediaViewerPage {
        try #require(viewer.pagesView.cellForItem(at: IndexPath(item: 0, section: 0)) as? MediaViewerPage)
    }

    private func wait(_ what: String, _ viewer: MediaViewerController, _ done: () -> Bool) async throws {
        try await untilEachTurn("\(what): \((try? page(viewer).playerStateForTest) ?? "no page")", seconds: 30, done)
    }

    /// The picked file goes once the smaller one is made: a viewer opened before that plays the
    /// new one.
    @Test func aVideoWhoseFileMovedPlaysFromItsNewPlace() async throws {
        let folder = try Folder()
        let picked = try folder.copy(await FixtureMedia.video(), as: "picked.mp4"), source = Source()
        source.now = picked
        let (viewer, window) = viewer(picked, source: source)
        defer { window.isHidden = true }
        let made = try folder.copy(picked, as: "made.mp4")
        try FileManager.default.removeItem(at: picked)
        try page(viewer).playForTest()
        // The model hears of the move a moment later.
        source.now = made
        try await wait("it plays", viewer) { (try? page(viewer).playedForTest) ?? 0 > 0.2 }
        try page(viewer).stop()
    }

    /// Its file replaced while it plays: the player goes on.
    @Test func aPlayingVideoGoesOnWhenItsFileIsReplaced() async throws {
        let folder = try Folder()
        let picked = try folder.copy(await FixtureMedia.video(), as: "picked.mp4"), source = Source()
        source.now = picked
        let (viewer, window) = viewer(picked, source: source)
        defer { window.isHidden = true }
        try page(viewer).playForTest()
        try await wait("it plays", viewer) { (try? page(viewer).playedForTest) ?? 0 > 0.5 }
        source.now = try folder.copy(picked, as: "made.mp4")
        try FileManager.default.removeItem(at: picked)
        try await wait("it goes on to near its end", viewer) { (try? page(viewer).playedForTest) ?? 0 > 8 }
        try page(viewer).stop()
    }

    /// The viewer closing: the video ends, and the frame it stopped on is still there to fly back.
    /// A page whose video never started has none.
    @Test func aClosingVideoKeepsTheFrameOnScreen() async throws {
        let folder = try Folder()
        let film = try folder.copy(await FixtureMedia.video(), as: "film.mp4"), source = Source()
        source.now = film
        let (viewer, window) = viewer(film, source: source)
        defer { window.isHidden = true }
        try page(viewer).stop()
        #expect(try page(viewer).freeze() == nil, "nothing plays yet")
        try page(viewer).playForTest()
        // Its state before its picture: the first frame may come after the clock starts.
        try await wait("it shows a frame", viewer) { (try? page(viewer).showsFrameForTest) == true && ((try? page(viewer).playedForTest) ?? 0) > 0.2 }
        let page = try page(viewer), surface = try #require(page.freeze())
        #expect(!page.isPlaying && surface.isDescendant(of: page) && surface.playerLayer.player?.rate == 0)
        let start = page.shownFrame(in: viewer.view), flight = VideoFlight(surface, from: start)
        viewer.view.addSubview(flight)
        // As a tile cuts its picture: it fills the square, its middle in the middle.
        flight.go(to: CGRect(x: 20, y: 40, width: 100, height: 100))
        let shown = surface.convert(surface.playerLayer.videoRect, to: flight)
        #expect(abs(shown.height - 100) < 1 && shown.width > 150 && abs(shown.midX - 50) < 1 && abs(shown.midY - 50) < 1, "\(shown)")
        #expect(surface.playerLayer.isReadyForDisplay && surface.playerLayer.player != nil)
        #expect(page.freeze() == nil, "only once")
    }

    /// Presented over a keyboard and covered before UIKit is done with that: it goes, it does not
    /// stay as an unseen screen over the chat.
    @Test func aViewerCoveredWhileItIsPresentedGoes() async throws {
        let folder = try Folder()
        let film = try folder.copy(await FixtureMedia.video(), as: "film.mp4"), source = Source()
        let media = ChatMedia(id: "v/0", index: 0, kind: .video, aspect: 16.0 / 9, file: film, durationSeconds: 10)
        let viewer = MediaViewerController(
            items: [MediaViewerItem(media: media, message: UUID(), sender: "Ana", date: Date())], index: 0, source: source, pictures: ChatMediaPictures()
        )
        let chat = UIViewController(), window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = chat
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        viewer.keyboardGoes = true
        chat.present(viewer, animated: true)
        viewer.closeNow()
        try await untilEachTurn("it is gone", seconds: 10) { chat.presentedViewController == nil }
        #expect(!viewer.isOpeningForTest || viewer.viewIfLoaded?.window == nil)
    }

    /// It plays by itself once open, and not when it was covered on the way there.
    @Test func anOpenedVideoPlaysByItselfUnlessItClosedMeanwhile() async throws {
        let folder = try Folder()
        let film = try folder.copy(await FixtureMedia.video(), as: "film.mp4"), source = Source()
        let (opened, first) = viewer(film, source: source)
        defer { first.isHidden = true }
        try await wait("it plays by itself", opened) { (try? page(opened).playedForTest) ?? 0 > 0.1 }
        try page(opened).stop()
        let (covered, second) = viewer(film, source: source)
        defer { second.isHidden = true }
        covered.closeNow()
        try await untilEachTurn("its opening ended") { !covered.isOpeningForTest }
        #expect(try page(covered).isPlaying == false)
    }

    /// The controls leave 3 s after the last touch while it plays, a tap brings them back, and at
    /// a pause they stay.
    @Test func theControlsLeaveWhileItPlaysAndStayWhenPaused() async throws {
        let folder = try Folder()
        let film = try folder.copy(await FixtureMedia.video(), as: "film.mp4")
        let source = Source()
        let (viewer, window) = viewer(film, source: source)
        defer { window.isHidden = true }
        try await wait("it plays", viewer) { (try? page(viewer).playedForTest) ?? 0 > 0.1 }
        #expect(viewer.chromeShownForTest)
        try await wait("they leave", viewer) { !viewer.chromeShownForTest }
        viewer.tapForTest()
        #expect(viewer.chromeShownForTest)
        let playback = try #require(try page(viewer).playback)
        playback.pause()
        try await wait("nothing sends them away", viewer) { !viewer.chromeLeavesForTest }
        #expect(viewer.chromeShownForTest, "paused: they stay")
        let at = playback.time
        playback.skip(-FixedChoices.messagesVideoSkip)
        #expect(playback.time == 0 && at > 0, "back past the start stops there")
        playback.skip(4)
        playback.skip(4)
        #expect(abs(playback.time - 8) < 0.01, "a run of skips adds up")
        try await wait("the player got there", viewer) { abs(playback.player.currentTime().seconds - 8) < 0.2 }
        playback.skip(FixedChoices.messagesVideoSkip)
        #expect(playback.time < playback.duration && playback.time > 9)
        try page(viewer).stop()
        #expect(!viewer.chromeShownForTest && viewer.view.subviews.contains { $0 is VideoRow && $0.isHidden })
    }

    /// The Duo's clock corner takes from one side: the row keeps to the window's middle, and so does
    /// the title where it is clear of the buttons there; else it stays between them.
    @Test func theRowAndTheTitleAreInTheWindowsMiddle() async throws {
        let folder = try Folder(), source = Source()
        let film = try folder.copy(await FixtureMedia.video(), as: "film.mp4")
        source.now = film
        let (viewer, window) = viewer(film, source: source)
        defer { window.isHidden = true }
        try page(viewer).playForTest()
        defer { try? page(viewer).stop() }
        for (size, corner, titled) in [(CGSize(width: 951, height: 669), CGFloat(82), true), (CGSize(width: 466, height: 678), 82, false)] {
            viewer.additionalSafeAreaInsets.right = corner
            viewer.view.frame = CGRect(origin: .zero, size: size)
            for _ in 0..<3 {
                viewer.view.setNeedsLayout()
                viewer.view.layoutIfNeeded()
            }
            let row = try #require(viewer.rowForTest), title = viewer.titleForTest
            #expect(abs(row.midX - size.width / 2) < 1 && row.minX >= 12, "\(size): \(row)")
            #expect((abs(title.midX - size.width / 2) < 1) == titled, "\(size): \(title)")
            #expect(title.maxX <= viewer.saveForTest.minX - 8, "\(size): \(title)")
        }
        let safe = UIEdgeInsets(top: 0, left: 0, bottom: 0, right: 82)
        #expect(MediaViewerController.titleShift(window: 466, safe: safe, title: 100, isRightToLeft: false) == 0)
        #expect(MediaViewerController.titleShift(window: 951, safe: safe, title: 100, isRightToLeft: true) == 41)
        #expect(MediaViewerController.titleShift(window: 402, safe: .zero, title: 100, isRightToLeft: false) == 0)
    }

    /// The last of several pages: a turn keeps its page, and the video in it goes on. No page from
    /// further back is made on the way: it could take the playing one's cell, which UIKit does only
    /// some of the time, so the pages asked for are what is checked.
    @Test func aPlayingVideoGoesOnWhenTheScreenTurns() async throws {
        let folder = try Folder()
        let film = try folder.copy(await FixtureMedia.video(), as: "film.mp4"), source = Source()
        source.now = film
        let items = (0..<8).map { at in
            MediaViewerItem(
                media: ChatMedia(id: "v\(at)/0", index: 0, kind: .video, aspect: 16.0 / 9, file: film, durationSeconds: 2),
                message: UUID(), sender: "Ana", date: Date()
            )
        }
        let viewer = MediaViewerController(items: items, index: 7, source: source, pictures: ChatMediaPictures())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = viewer
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        let last = { viewer.pagesView.cellForItem(at: IndexPath(item: 7, section: 0)) as? MediaViewerPage }
        viewer.pagesView.layoutIfNeeded()
        let playing = try #require(last())
        playing.playForTest()
        #expect(playing.isPlaying)
        for size in [CGSize(width: 844, height: 390), CGSize(width: 390, height: 844)] {
            source.asked = []
            viewer.view.frame = CGRect(origin: .zero, size: size)
            viewer.view.setNeedsLayout()
            viewer.view.layoutIfNeeded()
            #expect(viewer.pagesView.bounds.height == size.height, "it turned")
            #expect(playing.isPlaying && last() === playing, "at \(size)")
            #expect(source.asked.isSubset(of: ["v6/0", "v7/0"]), "at \(size): \(source.asked.sorted())")
        }
        playing.stop()
    }

    @Test func aVideoThatCannotPlaySaysSo() async throws {
        let folder = try Folder()
        let broken = try folder.write("broken.mp4", Data("no video".utf8))
        let (viewer, window) = viewer(broken, source: Source())
        defer { window.isHidden = true }
        try page(viewer).playForTest()
        try await wait("Play is back", viewer) { (try? page(viewer).playShownForTest) == true && (try? page(viewer).isPlaying) == false }
        func labels(_ view: UIView) -> [String] { ((view as? UILabel)?.text).map { [$0] } ?? view.subviews.flatMap(labels) }
        #expect(labels(viewer.view).contains(MessagesWording.couldNotRead), "\(labels(viewer.view))")
    }
}
#endif
