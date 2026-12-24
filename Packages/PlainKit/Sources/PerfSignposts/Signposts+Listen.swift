import os

// Listen to Page (docs/decisions.md, "Listen to Page").
extension Signposts {
    /// Interval: from Listen to Page (the page sheet's row) to the first word, the text read and
    /// cut into sentences and the voice picked off the main thread. Its end message is `spoken`,
    /// `empty` (no text), `failed` (no audio session) or `replaced`/`stopped` before a word.
    public static let listenStart: StaticString = "listen.start"
    /// Event: a control acted (play, pause, back, forward, speed, stop); the message names it and
    /// where it came from (pill, sheet, remote).
    public static let listenControl: StaticString = "listen.control"
    /// Event: Listen ended; the message says why (finished, stopped, closed, navigated, failed).
    public static let listenEnd: StaticString = "listen.end"
    /// Event: the system paused or resumed it (interrupted, resumed, routeLost, pageAudio).
    public static let listenAudio: StaticString = "listen.audio"
    /// Event: the pill's Listen glyph arrived or left (in, out), or changed face (playing, paused).
    public static let listenGlyph: StaticString = "listen.glyph"
}
