#if canImport(UIKit)
import AVFAudio
@testable import ShellUI
import Testing

/// Dictation puts the audio session back as it found it: left on record, every later intro of the
/// launch was silent (`SoundtrackPlayer.takeSession`). The session is the process's own, so one at
/// a time; no microphone is opened.
@Suite("Dictation's audio session", .serialized)
struct DictationSessionTests {
    private let session = AVAudioSession.sharedInstance()

    /// How the intro's music leaves the session, and how iOS gives it to an app.
    @Test func theSessionIsAsItWasBefore() throws {
        for (category, options) in [
            (AVAudioSession.Category.playback, AVAudioSession.CategoryOptions.mixWithOthers), (.soloAmbient, []), (.ambient, []),
        ] {
            try session.setCategory(category, mode: .default, options: options)
            let before = (session.category, session.mode, session.categoryOptions)
            let loan = try FieldDictation.SessionLoan(taking: session)
            #expect(session.category == .record)
            #expect(session.categoryOptions.contains(.duckOthers), "other apps' sound is ducked")
            loan.giveBack(session)
            #expect(session.category == before.0)
            #expect(session.mode == before.1)
            #expect(session.categoryOptions == before.2)
        }
    }

    /// A video or Listen to Page that took the session meanwhile keeps it.
    @Test func aSessionSomethingElseTookIsLeftAlone() throws {
        try session.setCategory(.playback, mode: .default, options: .mixWithOthers)
        let loan = try FieldDictation.SessionLoan(taking: session)
        try session.setCategory(.playback, mode: .spokenAudio, options: [])
        loan.giveBack(session)
        #expect(session.category == .playback && session.mode == .spokenAudio)
        try session.setCategory(.soloAmbient, mode: .default)
    }
}
#endif
