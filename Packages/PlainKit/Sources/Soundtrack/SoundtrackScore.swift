import BrowserCore
import Foundation

/// What the music plays for a screen (docs/research/intro-sound.md §2). A cue names a scene: a
/// mix of the five stems, which always play in sync. Changing the cue changes the mix.
public enum SoundtrackCue: Sendable, Hashable {
    /// The first-run intro's steps: the band grows as the sun climbs.
    case splash, promise, inside, icon, blocking, browseForMe, defaultBrowser
    /// Messages: its step and Passport's offer, typing a handle, the print.
    case messages, passportHandle, passportPrint
    /// Slide `slide` (from 0) of an update intro with `of` slides. Any count works with no new
    /// render: the slides climb a ladder of five scenes (`updateRung`).
    case update(slide: Int, of: Int)
    /// Plain's own places (docs/research/lobby-music.md): the calmer arrangement, which steps
    /// through `FixedChoices.lobbyArrangement` by itself and plays no figures.
    case lobby

    /// The scene's name in score.json.
    public var scene: String {
        switch self {
        case .splash: "splash"
        case .promise: "promise"
        case .inside: "inside"
        case .icon: "icon"
        case .blocking: "blocking"
        case .browseForMe: "browseForMe"
        case .defaultBrowser: "defaultBrowser"
        case .messages: "messages"
        case .passportHandle: "passportHandle"
        case .passportPrint: "passportPrint"
        case let .update(slide, count): "update-\(Self.updateRung(slide: slide, of: count))"
        case .lobby: LobbyArrangement.scene(step: 0)
        }
    }

    /// Whether a move to this cue lands a figure (a stinger). A place has no steps to mark.
    var playsFigures: Bool { self != .lobby }

    /// The rung (1 to 5) of an update intro's slide: the first slide is always the lowest and
    /// the last the highest, the ones between spread evenly; past five slides neighbors share a
    /// rung. One slide alone plays rung 4: warm, the tune low.
    public static func updateRung(slide: Int, of count: Int) -> Int {
        guard count > 1 else { return 4 }
        let position = Double(min(max(slide, 0), count - 1)) / Double(count - 1)
        return 1 + Int((position * 4).rounded())
    }
}

/// The lobby's arrangement over time (docs/research/lobby-music.md §3.2): the same piece with
/// fewer players, stepping through a short list of scenes on bar lines, so its colour changes
/// while its tune does not.
public enum LobbyArrangement {
    /// The scene of a step, counted from the launch's first lobby run; the list wraps.
    public static func scene(step: Int) -> String {
        let scenes = FixedChoices.lobbyArrangement
        return scenes[((step % scenes.count) + scenes.count) % scenes.count]
    }

    /// The frame of the next step after `frame`: the start of a pass of the loop (a bar line),
    /// every `lobbyArrangementPasses` passes, always ahead of `frame`.
    static func nextStepFrame(after frame: Int64, loopFrames: Int64) -> Int64 {
        let period = loopFrames * Int64(max(1, FixedChoices.lobbyArrangementPasses))
        return (max(frame, 0) / period + 1) * period
    }
}

/// The manifest the render script writes beside the clips (scripts/soundtrack.swift): the grid,
/// the files and each scene's stem volumes. The same file holds every note, for other readers
/// (haptics); the engine does not read those.
struct SoundtrackScore: Decodable, Sendable {
    struct Stem: Decodable, Sendable {
        var name: String
        var file: String
        /// Frames in the file before the loop begins.
        var loopStart: Int
    }
    struct Clip: Decodable, Sendable {
        var name: String
        var file: String
        var frames: Int
    }
    var version: Int
    var sampleRate: Int
    var bpm: Double
    var beatFrames: Int
    var loopBeats: Int
    var loopFrames: Int
    var stems: [Stem]
    /// Scene name to each stem's volume (0 to 1), in the order of `stems`.
    var scenes: [String: [Double]]
    var stingers: [String]
    var oneShots: [Clip]

    static let endingClip = "ending"
    static let stampClip = "stamp"

    /// The folder with the clips, score.json and NOTICE.txt.
    static var directory: URL? { Bundle.module.url(forResource: "Soundtrack", withExtension: nil) }

    static func load(from directory: URL) throws -> SoundtrackScore {
        let score = try JSONDecoder().decode(SoundtrackScore.self, from: Data(contentsOf: directory.appending(path: "score.json")))
        // The engine's math needs these; a manifest without them is unusable.
        guard score.version == 1, score.beatFrames > 0, score.beatFrames % 2 == 0, score.loopFrames == score.loopBeats * score.beatFrames,
              !score.stems.isEmpty, score.scenes.values.allSatisfy({ $0.count == score.stems.count }),
              score.stingers.allSatisfy({ name in score.oneShots.contains { $0.name == name } })
        else { throw CocoaError(.fileReadCorruptFile) }
        return score
    }

    func gains(for cue: SoundtrackCue) -> [Double] {
        gains(forScene: cue.scene)
    }

    func gains(forScene scene: String) -> [Double] {
        scenes[scene] ?? [Double](repeating: 0, count: stems.count)
    }

    func clip(_ name: String) -> Clip? { oneShots.first { $0.name == name } }
}

public enum SoundtrackCredits {
    /// The soundfont's acknowledgements and license, which ship with the rendered clips
    /// (Settings > About shows them).
    public static var noticeURL: URL? { SoundtrackScore.directory?.appending(path: "NOTICE.txt") }
}
