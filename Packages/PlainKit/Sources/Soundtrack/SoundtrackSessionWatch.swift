import BrowserCore
import Foundation
import os

/// Debug builds with `-PlainSoundtrackTrace`: every change of what an intro sounds with what
/// it was decided from, one line each, in the app's tmp folder (`tmp/PlainSoundtrackTrace.log`),
/// for pulling from a device with `devicectl device copy from`. Nothing otherwise. Any thread.
enum SoundtrackTrace {
    #if DEBUG
    static let isOn = ProcessInfo.processInfo.arguments.contains("-PlainSoundtrackTrace")
    private static let state = OSAllocatedUnfairLock<(handle: FileHandle?, start: ContinuousClock.Instant)>(initialState: (nil, .now))

    static var url: URL { FileManager.default.temporaryDirectory.appending(path: "PlainSoundtrackTrace.log") }
    #else
    static let isOn = false
    #endif

    static func log(_ line: @autoclosure () -> String) {
        #if DEBUG
        guard isOn else { return }
        let text = line()
        state.withLock { state in
            if state.handle == nil {
                FileManager.default.createFile(atPath: url.path(), contents: nil)
                state.handle = try? FileHandle(forWritingTo: url)
                state.start = .now
                _ = try? state.handle?.seekToEnd()
                state.handle?.write(Data("== trace \(Date().formatted(.iso8601)) pid \(ProcessInfo.processInfo.processIdentifier)\n".utf8))
            }
            let ms = Int(((ContinuousClock.now - state.start) / .milliseconds(1)).rounded())
            state.handle?.write(Data("\(ms) \(text)\n".utf8))
        }
        #endif
    }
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
