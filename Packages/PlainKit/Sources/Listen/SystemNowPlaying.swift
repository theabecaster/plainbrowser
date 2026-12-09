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
        for (command, target) in targets {
            command.removeTarget(target)
            command.isEnabled = false
        }
        targets = []
        isConnected = false
        #endif
    }

    #if os(iOS)
    private func connect() {
        guard !isConnected else { return }
        isConnected = true
        let center = MPRemoteCommandCenter.shared()
        func on(_ command: MPRemoteCommand, _ answer: @escaping @MainActor (MPRemoteCommandEvent) -> ListenRemoteCommand?) {
            command.isEnabled = true
            let target = command.addTarget { [weak self] event in
                MainActor.assumeIsolated {
                    guard let self, let command = answer(event) else { return .commandFailed }
                    self.onCommand?(command)
                    return .success
                }
            }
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
