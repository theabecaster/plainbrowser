#if os(iOS)
import Foundation
import MediaPlayer
import Synchronization
import Testing
@testable import Listen

/// MediaPlayer does not promise the main thread for a remote command: the handler must run anywhere
/// without Swift's isolation check ending the app.
@Suite struct RemoteCommandHandlerTests {
    @MainActor @Test func aRemoteCommandOffTheMainThreadIsCarriedOn() async {
        let got = Mutex<[ListenRemoteCommand]>([])
        nonisolated(unsafe) let handler = SystemNowPlaying.remoteHandler({ (_: Int) in .play }, deliver: { command in got.withLock { $0.append(command) } })
        nonisolated(unsafe) let refused = SystemNowPlaying.remoteHandler({ (_: Int) in nil }, deliver: { _ in })
        let (status, none, offMain) = await withCheckedContinuation { (done: CheckedContinuation<(MPRemoteCommandHandlerStatus, MPRemoteCommandHandlerStatus, Bool), Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                done.resume(returning: (handler(1), refused(1), !Thread.isMainThread))
            }
        }
        #expect(offMain)
        #expect(status == .success && none == .commandFailed)
        #expect(got.withLock { $0 } == [.play])
    }
}
#endif
