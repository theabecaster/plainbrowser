import os

// Listen to Page (docs/decisions.md, "Listen to Page").
extension Signposts {
    /// Interval: from Listen to Page to the first word. Its end message is `spoken`, `empty` (no
    /// text), `failed` (no audio session) or `replaced`/`stopped` before a word.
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
