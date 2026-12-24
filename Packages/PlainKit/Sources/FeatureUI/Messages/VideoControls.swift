#if os(iOS)
import AVKit
import BrowserCore
import DesignSystem
import UIKit

/// A chat video as it plays (owner, 2026-12-22: "there's two X's on the top left"): the system's
/// player brings its own Close with its controls, so the viewer plays on a bare layer and has one
/// row of its own. `VideoPlayback` owns the player, its sound and picture in picture.
@MainActor
final class VideoPlayback: NSObject, AVPictureInPictureControllerDelegate {
    let surface = VideoSurface()
    let player: AVPlayer
    private(set) var pip: AVPictureInPictureController?
    /// It started, stopped, moved, or may go to picture in picture now.
    var changed: (() -> Void)?
    private let length: Double
    private var ticks: Any?
    private var observers: [NSObjectProtocol] = []
    private var pipReady: NSKeyValueObservation?
    private var onOtherScreen: NSKeyValueObservation?
    /// Where a run of skips or a drag is heading; the player gets there a moment later.
    private var target: Double?
    private var hasStarted = false
    /// The sound is this video's, or about to be: from play until a pause, a failure or the end.
    private var sound: VideoSound.Claim?
    private var failure: NSKeyValueObservation?

    init(file: URL, seconds: Double?, pictureInPicture: Bool) {
        player = AVPlayer(playerItem: AVPlayerItem(url: file))
        length = seconds ?? 0
        super.init()
        surface.playerLayer.player = player
        surface.isUserInteractionEnabled = false
        if pictureInPicture, AVPictureInPictureController.isPictureInPictureSupported() {
            pip = AVPictureInPictureController(playerLayer: surface.playerLayer)
            pip?.canStartPictureInPictureAutomaticallyFromInline = true
            pip?.delegate = self
            pipReady = pip?.observe(\.isPictureInPicturePossible) { [weak self] _, _ in
                Task { @MainActor in self?.changed?() }
            }
        }
        // Told at once, paused too: the AirPlay icon's colour says it.
        onOtherScreen = player.observe(\.isExternalPlaybackActive) { [weak self] _, _ in
            Task { @MainActor in self?.changed?() }
        }
        failure = player.currentItem?.observe(\.status) { [weak self] item, _ in
            guard item.status == .failed else { return }
            Task { @MainActor in self?.letGoOfSound() }
        }
        ticks = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 4), queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.changed?() }
        }
        observers.append(NotificationCenter.default.addObserver(forName: AVPlayer.rateDidChangeNotification, object: player, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.rateChanged() }
        })
    }

    /// Paused, at its end or interrupted: the sound is given back at once, for what else played.
    private func rateChanged() {
        if player.rate == 0, hasStarted {
            hasStarted = false
            letGoOfSound()
        } else if player.rate != 0 {
            hasStarted = true
        }
        changed?()
    }

    private func letGoOfSound() {
        sound?.release()
        sound = nil
    }

    var item: AVPlayerItem? { player.currentItem }
    var isRunning: Bool { player.rate != 0 }
    var isMuted: Bool { player.isMuted }
    var isInPicture: Bool { pip?.isPictureInPictureActive == true }
    var duration: Double {
        guard let seconds = item?.duration.seconds, seconds.isFinite, seconds > 0 else { return length }
        return seconds
    }
    var time: Double {
        let now = target ?? player.currentTime().seconds
        return min(max(0, now.isFinite ? now : 0), max(duration, 0))
    }

    func play() {
        if duration > 0, time >= duration - 0.1 { seek(to: 0) }
        // Heard with the ring switch off, as a video opened in Messages is; set off the main
        // thread, and before the player starts (a session set later cuts its first sound).
        let claim = sound ?? VideoSound.Claim()
        sound = claim
        claim.hold { [weak self] in self?.player.play() }
    }

    func pause() {
        player.pause()
        letGoOfSound()
    }

    func toggle() { isRunning ? pause() : play() }

    func toggleSound() {
        player.isMuted.toggle()
        changed?()
    }

    func skip(_ seconds: Double) { seek(to: min(max(0, time + seconds), max(0, duration - 0.05))) }

    func seek(to seconds: Double) {
        target = seconds
        let slack = CMTime(value: 1, timescale: 10)
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: slack, toleranceAfter: slack) { [weak self] done in
            // A newer move took this one's place: that one ends it.
            guard done else { return }
            Task { @MainActor in
                self?.target = nil
                self?.changed?()
            }
        }
        changed?()
    }

    func togglePicture() {
        guard let pip else { return }
        pip.isPictureInPictureActive ? pip.stopPictureInPicture() : pip.startPictureInPicture()
    }

    /// Its picture is on this screen now: not before its first frame, nor while it is in picture in
    /// picture or on another screen.
    var showsFrame: Bool { surface.playerLayer.isReadyForDisplay && !isInPicture && !player.isExternalPlaybackActive }

    /// `keepsFrame`: the surface stays where it is, with the frame it stopped on.
    func end(keepsFrame: Bool = false) {
        changed = nil
        if let ticks { player.removeTimeObserver(ticks) }
        ticks = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        pipReady = nil
        failure = nil
        onOtherScreen = nil
        pip?.stopPictureInPicture()
        pip = nil
        player.pause()
        if !keepsFrame {
            surface.playerLayer.player = nil
            surface.removeFromSuperview()
        }
        letGoOfSound()
        hasStarted = false
    }

    nonisolated func pictureInPictureController(
        _ controller: AVPictureInPictureController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler done: @escaping (Bool) -> Void
    ) {
        // The viewer never left.
        done(true)
    }
}

final class VideoSurface: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

/// A video's last frame on its way back into its tile: the surface it played on, never a copy, cut
/// to the flight's shape as a tile cuts its picture. Only the scale moves, so nothing is laid out
/// again on the way.
final class VideoFlight: UIView {
    private let surface: VideoSurface
    private let picture: CGSize

    /// `start`: where the picture stands, in the flight's superview.
    init(_ surface: VideoSurface, from start: CGRect) {
        self.surface = surface
        let shown = surface.playerLayer.videoRect.size
        picture = shown.width > 0 && shown.height > 0 ? shown : start.size
        super.init(frame: start)
        clipsToBounds = true
        surface.removeFromSuperview()
        addSubview(surface)
        go(to: start)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func go(to target: CGRect) {
        frame = target
        let scale = max(target.width / max(1, picture.width), target.height / max(1, picture.height))
        surface.center = CGPoint(x: target.width / 2, y: target.height / 2)
        surface.transform = CGAffineTransform(scaleX: scale, y: scale)
    }
}

/// The sound of a chat's video: heard whatever the ring switch says, and what else was playing
/// comes back when it pauses or ends. Listen to Page and dictation use the same session.
nonisolated enum VideoSound {
    private static let queue = DispatchQueue(label: "dev.plain.video-sound", qos: .userInitiated)

    /// One claim on the sound. It is given back once, by whoever comes first: a second release would
    /// silence the video that plays by then.
    @MainActor final class Claim {
        private let id = UUID()
        private var isReleased = false

        /// `ready`: the sound is there, unless the claim was given back meanwhile.
        func hold(_ ready: @escaping @MainActor @Sendable () -> Void) {
            PageAudio.setSounding(true, by: id)
            // Listen to Page pauses, as it does for a page's sound.
            NotificationCenter.default.post(name: PageAudio.began, object: nil)
            queue.async { [weak self] in
                let session = AVAudioSession.sharedInstance()
                try? session.setCategory(.playback, mode: .moviePlayback)
                try? session.setActive(true)
                Task { @MainActor in
                    if self?.isReleased == false { ready() }
                }
            }
        }

        func release() {
            guard !isReleased else { return }
            isReleased = true
            PageAudio.setSounding(false, by: id)
            queue.async {
                let session = AVAudioSession.sharedInstance()
                // Listen or dictation has taken it over: it is theirs to end.
                guard session.category == .playback, session.mode == .moviePlayback else { return }
                try? session.setActive(false, options: .notifyOthersOnDeactivation)
            }
        }

        isolated deinit { release() }
    }
}

/// The viewer's one row for a playing video: play or pause, the time line over both times, sound,
/// AirPlay, and picture in picture where the phone allows it.
final class VideoRow: UIView {
    var playback: VideoPlayback? {
        didSet {
            isHidden = playback == nil
            if playback != nil { update() }
        }
    }
    /// The person used it: it stays a while longer.
    var used: (() -> Void)?
    private(set) var isDragging = false

    private let play = VideoRow.button("viewer.playPause")
    private let sound = VideoRow.button("viewer.sound")
    private let picture = VideoRow.button("viewer.pip")
    private let airPlay = UIImageView(image: UIImage(systemName: "airplayvideo"))
    private let line = VideoTimeLine()
    private static let symbol = UIImage.SymbolConfiguration(textStyle: .body, scale: .medium)
    private let elapsed = UILabel()
    private let left = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isHidden = true
        accessibilityIdentifier = "viewer.video"
        // Time runs one way in every language, as in the system's player.
        semanticContentAttribute = .playback
        backgroundColor = Palette.paperCard
        layer.cornerCurve = .continuous
        layer.cornerRadius = 22
        layer.borderWidth = 0.5
        maximumContentSizeCategory = .accessibilityLarge
        for label in [elapsed, left] {
            label.font = UIFontMetrics(forTextStyle: .caption2).scaledFont(for: .monospacedDigitSystemFont(ofSize: 11, weight: .medium))
            label.adjustsFontForContentSizeCategory = true
            label.textColor = Palette.inkSecondary
            // The time line says the time.
            label.isAccessibilityElement = false
        }
        let times = UIStackView(arrangedSubviews: [elapsed, UIView(), left])
        let middle = UIStackView(arrangedSubviews: [line, times])
        middle.axis = .vertical
        let route = AVRoutePickerView()
        // Its own icon keeps one size: ours is under it, as large as the others at every text size.
        route.tintColor = .clear
        route.activeTintColor = .clear
        airPlay.preferredSymbolConfiguration = Self.symbol
        airPlay.contentMode = .center
        // iOS's button is the one VoiceOver hears.
        airPlay.isAccessibilityElement = false
        airPlay.accessibilityElementsHidden = true
        airPlay.translatesAutoresizingMaskIntoConstraints = false
        route.insertSubview(airPlay, at: 0)
        NSLayoutConstraint.activate([
            airPlay.centerXAnchor.constraint(equalTo: route.centerXAnchor), airPlay.centerYAnchor.constraint(equalTo: route.centerYAnchor),
        ])
        route.prioritizesVideoDevices = true
        route.widthAnchor.constraint(equalToConstant: Metrics.tapTarget).isActive = true
        route.heightAnchor.constraint(equalToConstant: Metrics.tapTarget).isActive = true
        let row = UIStackView(arrangedSubviews: [play, middle, sound, route, picture])
        for stack in [times, middle, row] { stack.semanticContentAttribute = .playback }
        row.alignment = .center
        row.setCustomSpacing(Spacing.s, after: middle)
        row.setCustomSpacing(Spacing.xs, after: play)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor, constant: Spacing.xs),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Spacing.xs),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Spacing.xs),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Spacing.xs),
            line.heightAnchor.constraint(equalToConstant: 32),
        ])
        picture.configuration?.image = AVPictureInPictureController.pictureInPictureButtonStartImage
        picture.accessibilityLabel = MessagesWording.pictureInPicture
        play.addAction(UIAction { [weak self] _ in self?.act { $0.toggle() } }, for: .primaryActionTriggered)
        sound.addAction(UIAction { [weak self] _ in self?.act { $0.toggleSound() } }, for: .primaryActionTriggered)
        picture.addAction(UIAction { [weak self] _ in self?.act { $0.togglePicture() } }, for: .primaryActionTriggered)
        line.addAction(UIAction { [weak self] _ in self?.isDragging = true }, for: .touchDown)
        line.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            act { $0.seek(to: Double(self.line.value)) }
        }, for: .valueChanged)
        line.addAction(UIAction { [weak self] _ in
            self?.isDragging = false
            self?.used?()
        }, for: [.touchUpInside, .touchUpOutside, .touchCancel])
        line.step = { [weak self] seconds in self?.act { $0.skip(seconds) } }
        paint()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (row: VideoRow, _) in row.paint() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func paint() { layer.borderColor = Palette.paperHairline.resolvedColor(with: traitCollection).cgColor }

    private func act(_ change: (VideoPlayback) -> Void) {
        guard let playback else { return }
        change(playback)
        used?()
    }

    /// As the player is now.
    func update() {
        guard let playback else { return }
        let running = playback.isRunning, time = playback.time, length = playback.duration
        play.configuration?.image = UIImage(systemName: running ? "pause.fill" : Glyph.play.rawValue)
        play.accessibilityLabel = running ? MessagesWording.pauseVideo : MessagesWording.playVideo
        sound.configuration?.image = UIImage(systemName: playback.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
        sound.accessibilityLabel = playback.isMuted ? MessagesWording.unmute : MessagesWording.mute
        airPlay.tintColor = playback.player.isExternalPlaybackActive ? Palette.accentOnGlass : Palette.ink
        picture.isHidden = playback.pip?.isPictureInPicturePossible != true
        line.maximumValue = Float(max(length, 0.1))
        if !isDragging { line.value = Float(time) }
        elapsed.text = MessagesWording.duration(time.rounded(.down))
        left.text = "−" + MessagesWording.duration(max(0, length.rounded() - time.rounded(.down)))
        line.accessibilityValue = "\(MessagesWording.duration(time.rounded(.down))) / \(MessagesWording.duration(length))"
    }

    private static func button(_ identifier: String) -> UIButton {
        var configuration = UIButton.Configuration.plain()
        configuration.preferredSymbolConfigurationForImage = symbol
        configuration.baseForegroundColor = Palette.ink
        configuration.contentInsets = .zero
        let button = UIButton(configuration: configuration)
        button.accessibilityIdentifier = identifier
        button.widthAnchor.constraint(equalToConstant: Metrics.tapTarget).isActive = true
        button.heightAnchor.constraint(equalToConstant: Metrics.tapTarget).isActive = true
        return button
    }
}

/// The time line: a finger 44 pt round it holds it, and VoiceOver moves it 10 s at a time.
private final class VideoTimeLine: UISlider {
    var step: ((Double) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        minimumTrackTintColor = Palette.ink
        maximumTrackTintColor = Palette.ink.withAlphaComponent(0.2)
        semanticContentAttribute = .playback
        accessibilityIdentifier = "viewer.timeline"
        accessibilityLabel = MessagesWording.videoTimeLine
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { bounds.insetBy(dx: -4, dy: -8).contains(point) }
    override func accessibilityIncrement() { step?(FixedChoices.messagesVideoSkip) }
    override func accessibilityDecrement() { step?(-FixedChoices.messagesVideoSkip) }
}
#endif
