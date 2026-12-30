#if canImport(UIKit)
import BrowserCore
import Foundation
import PerfSignposts
import UIKit

/// What one window remembers for the next launch (docs/decisions.md, "Launch: the last tab first"): a `LaunchHint` in user defaults (in memory by
/// the time the scene connects, so the first frame reads no disk) and a full-size picture of the page on screen, a JPEG beside the tab
/// thumbnails, taken when the app resigns active.
public final class LaunchMemory {
    private let defaults: UserDefaults
    /// Nil when the scene doesn't know its window. An empty value marks a window that showed no page when it last left: it opens to search, never
    /// to another window's page.
    private let windowKey: String?
    /// The hint any window left last: the best guess for a scene the system made new (the app was swiped away), which has no window id. Launch
    /// checks it against the tab the restored session selects.
    private let lastKey: String
    public let windowID: UUID?
    private let directory: URL
    /// A snapshot that comes back after a newer save, or a clear, is dropped.
    private var generation = 0
    /// Writes and deletes, one after another in the order issued.
    private var fileWork: Task<Void, Never>?
    /// So a read of the same bytes never runs the JSON decoder again on the main thread.
    private var decoded: (data: Data, hint: LaunchHint?)?

    private static let keyPrefix = "plain.launch."

    /// `directory`: for the pictures.
    public init(directory: URL, defaults: UserDefaults = TestIsolation.defaults, windowID: UUID?) {
        self.defaults = defaults
        self.directory = directory
        self.windowID = windowID
        windowKey = windowID.map { Self.keyPrefix + $0.uuidString }
        lastKey = Self.keyPrefix + "last"
    }

    /// This window's, else the one any window left last.
    public var hint: LaunchHint? {
        if let windowKey, let data = defaults.data(forKey: windowKey) {
            return decode(data)
        }
        return defaults.data(forKey: lastKey).flatMap(decode)
    }

    /// Another window may write the last hint, so the bytes are compared, never assumed.
    private func decode(_ data: Data) -> LaunchHint? {
        if let decoded, decoded.data == data { return decoded.hint }
        let hint = data.isEmpty ? nil : try? JSONDecoder().decode(LaunchHint.self, from: data)
        #if DEBUG
        decodeCount += 1
        #endif
        decoded = (data, hint)
        return hint
    }

    #if DEBUG
    private(set) var decodeCount = 0
    #endif

    public func startDecodingPicture(for hint: LaunchHint) -> LaunchPicture {
        LaunchPicture(file: directory.appending(path: hint.picture))
    }

    /// The snapshot counts only if no save or clear came after this.
    func beginSave() -> Int {
        generation += 1
        return generation
    }

    /// The picture is written first, under a new name, and the hint naming it only once that succeeded, so a hint never points at another page's
    /// picture.
    func save(_ hint: LaunchHint, picture: UIImage, generation: Int) {
        guard generation == self.generation else { return }
        let window = hint.windowID
        let name = "\(window.uuidString)-\(UUID().uuidString).jpg"
        let url = directory.appending(path: name)
        let directory = directory
        enqueue { [weak self] in
            let written = await Self.writeJPEG(picture, to: url)
            #if DEBUG
            LaunchDiagnostics.noteSave(written ? "written" : "notWritten")
            #endif
            guard let self, written, generation == self.generation else {
                #if DEBUG
                LaunchDiagnostics.noteSave("dropped")
                #endif
                await Self.delete(url)
                return
            }
            var hint = hint
            hint.picture = name
            self.publish(hint)
            #if DEBUG
            LaunchDiagnostics.noteSave("published")
            #endif
            await Self.deletePictures(of: window, in: directory, keeping: name)
        }
    }

    /// The page on screen has not painted yet: what this window remembered stays, and only the time it left moves on. A pending older save still
    /// lands.
    func keep(leftAt: Date, generation: Int) {
        guard generation == self.generation, var hint else { return }
        hint.leftAt = leftAt
        publish(hint)
    }

    /// The page has not painted, and the picture remembered is of another tab or address: the next launch shows the paper under its bar, never the
    /// white of the unpainted page. The window's older pictures go.
    func saveHintOnly(_ hint: LaunchHint, generation: Int) {
        guard generation == self.generation else { return }
        var hint = hint
        hint.picture = ""
        publish(hint)
        let window = hint.windowID, directory = directory
        enqueue { await Self.deletePictures(of: window, in: directory, keeping: nil) }
    }

    /// The window shows no page (or one Plain keeps no picture of): its next launch opens to search.
    func clear() {
        generation += 1
        if let windowKey { defaults.set(Data(), forKey: windowKey) }
        if let last = defaults.data(forKey: lastKey).flatMap(decode), last.windowID == windowID || windowID == nil {
            defaults.removeObject(forKey: lastKey)
        }
        guard let windowID else { return }
        let directory = directory
        enqueue { await Self.deletePictures(of: windowID, in: directory, keeping: nil) }
    }

    /// Unless a newer save or clear came after `generation` began.
    func clear(ifCurrent generation: Int) {
        guard generation == self.generation else { return }
        clear()
    }

    private func publish(_ hint: LaunchHint) {
        guard let data = try? JSONEncoder().encode(hint) else { return }
        if let windowKey { defaults.set(data, forKey: windowKey) }
        defaults.set(data, forKey: lastKey)
        decoded = (data, hint)
    }

    /// So an older picture never lands last.
    private func enqueue(_ work: @escaping () async -> Void) {
        let previous = fileWork
        fileWork = Task {
            await previous?.value
            await work()
        }
    }

    /// For the app going to the background.
    func waitForWrites() async {
        await fileWork?.value
    }

    /// False when it could not be written.
    @concurrent
    private nonisolated static func writeJPEG(_ image: UIImage, to url: URL) async -> Bool {
        let interval = Signposts.signposter.beginInterval(Signposts.launchPictureSave)
        defer { Signposts.signposter.endInterval(Signposts.launchPictureSave, interval) }
        guard let data = image.jpegData(compressionQuality: LaunchChoices.jpegQuality) else { return false }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    @concurrent
    private nonisolated static func delete(_ url: URL) async {
        try? FileManager.default.removeItem(at: url)
    }

    @concurrent
    private nonisolated static func deletePictures(of window: UUID, in directory: URL, keeping: String?) async {
        let prefix = window.uuidString + "-"
        let files = (try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
        for file in files where file.hasPrefix(prefix) && file != keeping {
            try? FileManager.default.removeItem(at: directory.appending(path: file))
        }
    }
}

/// Read and decoded off the main thread from the moment it is made. The first frame waits for it at most `FixedChoices.launchPictureWait`.
public nonisolated final class LaunchPicture: @unchecked Sendable {
    private let lock = NSLock()
    private let done = DispatchSemaphore(value: 0)
    private var finished = false
    private var image: UIImage?

    #if DEBUG
    /// For the UI tests (`LaunchDiagnostics`).
    private var decodeNote = "decoding"
    var diagnostic: String { lock.withLock { decodeNote } }
    private let madeAt = ContinuousClock.now
    #endif

    init(file: URL) {
        let interval = Signposts.signposter.beginInterval(Signposts.launchPictureDecode)
        Task.detached(priority: .userInitiated) { [self] in
            #if DEBUG
            let exists = FileManager.default.fileExists(atPath: file.path(percentEncoded: false))
            let started = ContinuousClock.now
            #endif
            // So Core Animation draws it without a decode on the main thread.
            let decoded = UIImage(contentsOfFile: file.path(percentEncoded: false))?.preparingForDisplay()
            lock.withLock {
                image = decoded
                finished = true
                #if DEBUG
                decodeNote = "file=\(exists ? "yes" : "no") decode=\(decoded == nil ? "none" : "ok") colour=\(LaunchDiagnostics.colour(of: decoded)) "
                    + "start=\(LaunchDiagnostics.ms(started - madeAt))ms end=\(LaunchDiagnostics.ms(ContinuousClock.now - madeAt))ms"
                #endif
            }
            done.signal()
            Signposts.signposter.endInterval(Signposts.launchPictureDecode, interval, "\(decoded == nil ? "none" : "decoded")")
        }
    }

    /// Nil when there is no picture or it is not ready in time.
    func take(waitingUpTo timeout: Duration) -> UIImage? {
        if let ready = lock.withLock({ finished ? image : nil }) { return ready }
        if lock.withLock({ finished }) { return nil }
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.launchPictureWait)
        let nanoseconds = Int(timeout.components.seconds) * 1_000_000_000 + Int(timeout.components.attoseconds / 1_000_000_000)
        let result = done.wait(timeout: .now() + .nanoseconds(nanoseconds))
        if result == .success { done.signal() }
        signposter.endInterval(Signposts.launchPictureWait, interval, "\(result == .success ? "ready" : "timedOut")")
        return lock.withLock { image }
    }

    /// For a first frame that went without it.
    func whenReady() async -> UIImage? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                done.wait()
                done.signal()
                continuation.resume(returning: lock.withLock { image })
            }
        }
    }
}

#if DEBUG
nonisolated enum LaunchDiagnostics {
    static let saveKey = "plain.launch.debug.save"

    static func ms(_ d: Duration) -> Int {
        Int(d.components.seconds) * 1000 + Int(d.components.attoseconds / 1_000_000_000_000_000)
    }

    static func noteSave(_ step: String) {
        let defaults = TestIsolation.defaults
        let earlier = defaults.string(forKey: saveKey) ?? ""
        defaults.set(earlier + step + " ", forKey: saveKey)
    }

    static func startSave() {
        TestIsolation.defaults.set("", forKey: saveKey)
    }

    static var lastSave: String { TestIsolation.defaults.string(forKey: saveKey) ?? "" }

    static func colour(of image: UIImage?) -> String {
        guard let cg = image?.cgImage,
              let pixel = cg.cropping(to: CGRect(x: cg.width / 3, y: cg.height / 10, width: 1, height: 1)) else { return "none" }
        var rgba = [UInt8](repeating: 0, count: 4)
        let context = CGContext(
            data: &rgba, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        context?.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return "\(rgba[0]),\(rgba[1]),\(rgba[2])"
    }
}
#endif

nonisolated enum LaunchChoices {
    /// Longer than `EngineChoices.webKitReplyTimeout`: the app is leaving, nothing waits on the picture, and a busy page still gets one.
    static let snapshotTimeout: Duration = .seconds(2)
    /// Whether the page has painted: a painted one answers at once; one still loading is not pictured.
    static let paintAskMs = 300
    static let jpegQuality: CGFloat = 0.75
}
#endif
