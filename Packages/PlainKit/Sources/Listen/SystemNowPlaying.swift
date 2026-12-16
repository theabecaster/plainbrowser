import BrowserCore
import Foundation
#if os(iOS)
import MediaPlayer
#endif

/// The lock screen's and Control Center's Now Playing, and the commands they and AirPods send
/// (`MPNowPlayingInfoCenter`, `MPRemoteCommandCenter`). Play, Pause, Next and Previous (a
/// paragraph each way, as in Plain's own control), and the speeds where the system shows them.
/// No scrubbing: a place in speech is found by paragraph, and the time is an estimate.
@MainActor final class SystemNowPlaying: ListenNowPlaying {
    var onCommand: ((ListenRemoteCommand) -> Void)?
    private var isConnected = false
    #if os(iOS)
    private var targets: [(MPRemoteCommand, Any)] = []
    #endif

    func show(_ info: ListenNowPlayingInfo) {
        #if os(iOS)
        connect()
        var values: [String: Any] = [
            MPMediaItemPropertyTitle: info.title,
            MPMediaItemPropertyPlaybackDuration: info.duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: info.elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: info.rate,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: info.speed,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        if let artist = info.artist { values[MPMediaItemPropertyArtist] = artist }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = values
        MPRemoteCommandCenter.shared().changePlaybackRateCommand.supportedPlaybackRates = FixedChoices.listenSpeeds.map { NSNumber(value: $0) }
        #endif
    }

    func clear() {
        #if os(iOS)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        for (command, _) in targets { command.isEnabled = false }
        release()
        #endif
    }

    func release() {
        #if os(iOS)
        // Only Listen's own targets go; whether a command is on is left to whoever plays now.
        for (command, target) in targets { command.removeTarget(target) }
        targets = []
        isConnected = false
        #endif
    }

    /// A remote command's handler, made outside the main actor: MediaPlayer does not promise the
    /// main thread, and a handler written in this main-actor class would trap anywhere else.
    nonisolated static func remoteHandler<Event>(_ answer: @escaping @Sendable (Event) -> ListenRemoteCommand?,
                                                 deliver: @escaping @Sendable (ListenRemoteCommand) -> Void)
        -> @Sendable (Event) -> MPRemoteCommandHandlerStatus {
        { event in
            guard let command = answer(event) else { return .commandFailed }
            deliver(command)
            return .success
        }
    }

    #if os(iOS)
    private func connect() {
        guard !isConnected else { return }
        isConnected = true
        let center = MPRemoteCommandCenter.shared()
        func on(_ command: MPRemoteCommand, _ answer: @escaping @Sendable (MPRemoteCommandEvent) -> ListenRemoteCommand?) {
            command.isEnabled = true
            // MediaPlayer calls handlers on the main thread, but does not promise it: the command
            // is read where it arrives and carried to the main actor.
            let deliver: @Sendable (ListenRemoteCommand) -> Void = { [weak self] command in
                let send = { @MainActor @Sendable in self?.onCommand?(command) }
                if Thread.isMainThread { MainActor.assumeIsolated { send() } } else { DispatchQueue.main.async { MainActor.assumeIsolated { send() } } }
            }
            let target = command.addTarget(handler: Self.remoteHandler(answer, deliver: deliver))
            targets.append((command, target))
        }
        on(center.playCommand) { _ in .play }
        on(center.pauseCommand) { _ in .pause }
        on(center.togglePlayPauseCommand) { _ in .toggle }
        on(center.nextTrackCommand) { _ in .skipForward }
        on(center.previousTrackCommand) { _ in .skipBack }
        on(center.changePlaybackRateCommand) { event in
            (event as? MPChangePlaybackRateCommandEvent).map { .speed(Double($0.playbackRate)) }
        }
        // A podcast's 15-second skips would hide Next and Previous; scrubbing an estimate would
        // land mid-word.
        center.skipForwardCommand.isEnabled = false
        center.skipBackwardCommand.isEnabled = false
        center.changePlaybackPositionCommand.isEnabled = false
    }
    #endif
}
