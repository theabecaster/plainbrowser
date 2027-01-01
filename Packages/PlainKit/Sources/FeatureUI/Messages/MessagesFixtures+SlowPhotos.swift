#if DEBUG
import Darwin
import Foundation

/// The `slow-photos` scenario: photos that come in over a made-up slow link, for films and measurements
/// (`PhotoComingCaptureTests`). `-PlainSlowPhotos <folder>` holds the pictures the test drew;
/// `-PlainSlowPhotosPlay <scene,…>` says what plays. The folder's `scenes.txt` gets each scene's time, and "end".
extension MessagesFixtureModel {
    private static let ivy = ChatPerson(id: id(6), name: "Ivy Tran", handle: "ivy")

    private static func argument(_ name: String) -> String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    func buildSlowPhotos() {
        let words = [(true, "How was the lake?"), (false, "Cold! And so quiet"), (true, "Did you take any pictures?"), (false, "A few. One bar up here, they may take a while")]
        let messages = words.enumerated().map { index, line in
            ChatMessage(
                id: Self.id(3000 + index), sender: line.0 ? me : Self.ivy, isOwn: line.0, text: line.1, date: now.addingTimeInterval(Double(index - 4) * 60),
                delivery: line.0 ? .read : nil
            )
        }
        add(MediaConversation.ivy, title: Self.ivy.name, people: [Self.ivy], messages: messages, pinned: true)
    }

    func playSlowPhotos() {
        guard let path = Self.argument("-PlainSlowPhotos") else { return }
        let folder = URL(filePath: path, directoryHint: .isDirectory)
        let scenes = (Self.argument("-PlainSlowPhotosPlay") ?? "photo").split(separator: ",").map(String.init)
        slowPhotosPlay = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            for scene in scenes {
                await Self.note(scene, in: folder)
                await self?.play(scene, folder)
                try? await Task.sleep(for: .seconds(2.5))
            }
            await Self.note("end", in: folder)
        }
    }

    @concurrent private nonisolated static func note(_ line: String, in folder: URL) async {
        let file = folder.appending(path: "scenes.txt")
        let old = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        try? (old + String(format: "%.3f %@\n", Date().timeIntervalSince1970, line)).write(to: file, atomically: true, encoding: .utf8)
    }

    @concurrent private nonisolated static func preview(_ picture: Int, in folder: URL) async -> Data? {
        try? Data(contentsOf: folder.appending(path: "\(picture)-preview.jpg"))
    }

    /// When how much is here: seconds and shares.
    private typealias Link = [(at: Double, share: Double)]

    private func play(_ scene: String, _ folder: URL) async {
        switch scene {
        case "photo":
            await arrive([0], folder, links: [[(0, 0), (1.2, 0.1), (2.6, 0.35), (3.6, 0.4), (5, 0.68), (6.4, 0.8), (8, 1)]])
        case "long":
            await arrive([1], folder, links: [[(0, 0), (4, 0.06), (9, 0.24), (13, 0.36), (17, 0.4), (22, 0.7), (26, 0.84), (30, 1)]])
        case "stall":
            await arrive([2], folder, links: [[(0, 0), (4, 0.2), (8, 0.45), (28, 0.45), (30, 0.55), (34, 0.86), (37, 1)]])
        case "steps":
            await arrive([3], folder, links: [[(0, 0), (4, 0.3), (12, 1)]], smallerAt: 0.3)
        case "album":
            await arrive([4, 0, 5, 1], folder, links: [
                [(0, 0), (3, 0.4), (6, 1)], [(0.5, 0), (5, 0.4), (9, 1)], [(1, 0), (6, 0.35), (12, 1)], [(6, 0), (14, 1)],
            ])
        case "pile":
            // Swiped by the test at 8 s, to one that is not here.
            await arrive([4, 0, 5, 1], folder, links: [
                [(0, 0), (5, 1)], [(0.5, 0), (8, 0.45), (13, 1)], [(4, 0), (15, 0.5), (32, 0.5), (36, 1)], [(10, 0), (15, 0.3), (32, 0.3), (39, 1)],
            ])
        case "video":
            await arrive([5], folder, links: [[(0, 0), (3, 0.3), (6, 0.7), (9, 1)]], video: true)
        case "awaited":
            // Still on its way up at the friend's, then here.
            await arrive([0], folder, links: [[(0, 0), (2, 0.4), (4, 1)]], awaited: 6)
        case "now":
            await arrive([4], folder, links: [[(0, 0), (0.3, 1)]])
        default:
            // `cost<photos>-<seconds>`: none ends; what this process used meanwhile.
            guard scene.hasPrefix("cost") else { return }
            let parts = scene.dropFirst(4).split(separator: "-").compactMap { Int($0) }
            guard parts.count == 2 else { return }
            await cost(photos: parts[0], seconds: parts[1], folder)
        }
    }

    private func incoming(_ pictures: [Int], _ folder: URL, video: Bool = false, state: ChatMedia.State = .loading) async -> UUID {
        let id = UUID()
        var message = ChatMessage(id: id, sender: Self.ivy, isOwn: false, text: "", date: Date())
        for (index, picture) in pictures.enumerated() {
            message.media.append(ChatMedia(
                id: ChatMedia.id(of: id, index: index), index: index, kind: video ? .video : .photo, aspect: Self.slowAspects[picture],
                thumb: await Self.preview(picture, in: folder), durationSeconds: video ? 3 : nil, state: state
            ))
        }
        if state == .loading { transfers[id] = 0 }
        appendMessage(message, to: MediaConversation.ivy)
        return id
    }

    /// Width over height, as the test draws them.
    nonisolated static let slowAspects = [0.75, 1.5, 0.8, 1.3333, 1, 0.75]

    private func arrive(_ pictures: [Int], _ folder: URL, links: [Link], smallerAt: Double? = nil, video: Bool = false, awaited: Double? = nil) async {
        let id = await incoming(pictures, folder, video: video, state: awaited == nil ? .loading : .awaited)
        let conversation = MediaConversation.ivy
        if let awaited {
            try? await Task.sleep(for: .seconds(awaited))
            change(id, in: conversation) { for index in $0.media.indices { $0.media[index].state = .loading } }
            transfers[id] = 0
        }
        let start = ContinuousClock.now
        var left = Set(pictures.indices), told = [Int: Double]()
        while !left.isEmpty, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(120))
            let time = Double((ContinuousClock.now - start).components.attoseconds) / 1e18 + Double((ContinuousClock.now - start).components.seconds)
            for index in left.sorted() {
                let share = Self.share(links[index], at: time), before = told[index] ?? 0
                if share >= 1 {
                    left.remove(index)
                    itemTransfers[id]?[index] = nil
                    let name = video ? "\(pictures[index])-video.mp4" : "\(pictures[index])-full.jpg"
                    change(id, in: conversation) {
                        $0.media[index].file = folder.appending(path: name)
                        $0.media[index].state = .ready
                    }
                } else if share - before >= 0.02 {
                    // The engine's own step.
                    told[index] = share
                    itemTransfers[id, default: [:]][index] = share
                    transfers[id] = max(transfers[id] ?? 0, share)
                    if let smallerAt, before < smallerAt, share >= smallerAt {
                        change(id, in: conversation) { $0.media[index].smaller = folder.appending(path: "\(pictures[index])-middle.jpg") }
                    }
                }
            }
        }
        transfers[id] = nil
        itemTransfers[id] = nil
    }

    private static func share(_ link: Link, at time: Double) -> Double {
        guard let next = link.firstIndex(where: { $0.at > time }) else { return 1 }
        guard next > 0 else { return 0 }
        let a = link[next - 1], b = link[next]
        return a.share + (b.share - a.share) * (time - a.at) / (b.at - a.at)
    }

    /// Six on screen: two messages of three, opened by the test, or six small ones where it is not.
    private func cost(photos: Int, seconds: Int, _ folder: URL) async {
        var ids: [UUID] = []
        for index in 0..<photos { ids.append(await incoming([[1, 3][index % 2]], folder)) }
        try? await Task.sleep(for: .seconds(4))
        let before = Self.processorSeconds()
        var share = 0.02
        for second in 0..<seconds {
            try? await Task.sleep(for: .seconds(1))
            // Half an hour's photo, told every 2%.
            guard second % 36 == 0 else { continue }
            share += 0.02
            for id in ids {
                itemTransfers[id] = [0: share]
                transfers[id] = share
            }
        }
        let used = Self.processorSeconds() - before
        await Self.note(String(format: "cost photos=%d seconds=%d processor=%.3f", photos, seconds, used), in: folder)
        for id in ids {
            transfers[id] = nil
            itemTransfers[id] = nil
            history[MediaConversation.ivy]?.removeAll { $0.id == id }
        }
    }

    private nonisolated static func processorSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }
}
#endif
