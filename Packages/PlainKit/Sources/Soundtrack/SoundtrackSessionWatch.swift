import BrowserCore
import Foundation
import os

/// Plain's own changes to audio: the soundtrack's category and engine, the haptic engine. iOS can
/// report one of them to Plain as "other audio" (the silence-secondary-audio hint), so for a
/// moment after each one the hint is not believed (docs/research/intro-sound.md, "Other audio").
/// Any thread.
enum OwnAudioChanges {
    private static let last = OSAllocatedUnfairLock<ContinuousClock.Instant?>(initialState: nil)

    static func mark(_ what: @autoclosure () -> String) {
        last.withLock { $0 = .now }
        SoundtrackTrace.log("own change: \(what())")
    }

    /// Seconds since the last of Plain's own changes; nil when there was none.
    static var secondsSinceLast: Double? {
        last.withLock { instant in
            instant.map { (ContinuousClock.now - $0) / .seconds(1) }
        }
    }
}

/// What a silence-secondary-audio hint means, given how long ago Plain changed audio itself.
/// Pure, so the window is tested without a session.
enum OtherAudioHint: Equatable {
    /// Their audio began: the run goes silent.
    case began
    /// Too soon after Plain's own change to believe: look again once the window is over, by
    /// asking only whether another app plays (never the hint again).
    case recheck(after: Double)
    /// Their audio ended: look whether another app still plays, and if not, the music returns.
    case ended

    static func decide(begin: Bool, sinceOwnChange: Double?, quiet: Double = FixedChoices.soundtrackOwnChangeQuiet) -> OtherAudioHint {
        guard begin else { return .ended }
        if let since = sinceOwnChange, since < quiet { return .recheck(after: quiet - since) }
        return .began
    }
}

/// Why the soundtrack went silent, in Debug builds (Plain Dev): every audibility change with what
/// it was decided from, one line each, in the app's tmp folder (`tmp/PlainSoundtrackTrace.log`),
/// for pulling from a device with `devicectl device copy from`. Kept across launches up to a size,
/// so a silence can be read the next day. `-PlainSoundtrackTrace` adds a line per touch. Test runs
/// write only with that argument; Release builds never. Any thread; the disk is its own queue's.
enum SoundtrackTrace {
    #if DEBUG
    /// Every touch too.
    static let isOn = ProcessInfo.processInfo.arguments.contains("-PlainSoundtrackTrace")
    static let keeps = isOn || !TestIsolation.isActive
    private static let queue = DispatchQueue(label: "plain.soundtrack.trace", qos: .utility)
    private static let start = ContinuousClock.now
    nonisolated(unsafe) private static var handle: FileHandle?
    nonisolated(unsafe) private static var size: UInt64 = 0
    private static let sizeLimit: UInt64 = 256 * 1024

    static var url: URL { FileManager.default.temporaryDirectory.appending(path: "PlainSoundtrackTrace.log") }
    #else
    static let isOn = false
    static let keeps = false
    #endif

    static func log(_ line: @autoclosure () -> String) {
        #if DEBUG
        guard keeps else { return }
        let text = line()
        let ms = Int(((ContinuousClock.now - start) / .milliseconds(1)).rounded())
        queue.async {
            if handle == nil {
                if !FileManager.default.fileExists(atPath: url.path()) { FileManager.default.createFile(atPath: url.path(), contents: nil) }
                handle = try? FileHandle(forWritingTo: url)
                size = (try? handle?.seekToEnd()) ?? 0
                write("== trace \(Date().formatted(.iso8601)) pid \(ProcessInfo.processInfo.processIdentifier)\n")
            }
            write("\(ms) \(text)\n")
        }
        #endif
    }

    #if DEBUG
    /// On `queue`. A full log starts again from nothing.
    private static func write(_ line: String) {
        let data = Data(line.utf8)
        if size + UInt64(data.count) > sizeLimit {
            try? handle?.truncate(atOffset: 0)
            size = 0
        }
        handle?.write(data)
        size += UInt64(data.count)
    }
    #endif

    /// An error as the log names it: never its text.
    static func code(_ error: any Error) -> String { "\((error as NSError).domain) \((error as NSError).code)" }
}

/// Where a touch is scheduled against the sound it belongs to.
enum HapticTiming {
    /// Seconds added to every touch's time: minus the Taptic Engine's own delay, plus (Debug
    /// builds, `-PlainIntroHapticsOffsetMs <n>`) an offset to compare variants on the device.
    static let touchOffset: Double = -FixedChoices.introHapticsTapticLatency + debugOffset

    static let debugOffset: Double = {
        #if DEBUG
        offset(arguments: ProcessInfo.processInfo.arguments)
        #else
        0
        #endif
    }()

    static func offset(arguments: [String]) -> Double {
        guard let index = arguments.firstIndex(of: "-PlainIntroHapticsOffsetMs"), index + 1 < arguments.count,
              let ms = Double(arguments[index + 1]) else { return 0 }
        return ms / 1000
    }
}
