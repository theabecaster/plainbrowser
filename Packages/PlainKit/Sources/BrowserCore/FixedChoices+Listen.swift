import Foundation

// Listen to Page (docs/decisions.md, "Listen to Page"): the page's article read aloud by the
// system's voice, on the lock screen and AirPods too.
extension FixedChoices {
    /// The speeds offered, as multiples of the voice's normal pace. No free slider: a step is
    /// easier to find again than a value.
    public static let listenSpeeds: [Double] = [0.75, 1, 1.25, 1.5, 2]
    /// Normal pace until the user picks another; the pick is then remembered for every page
    /// (one person reads at one pace), never per site.
    public static let listenDefaultSpeed = 1.0
    /// The voice's rate (`AVSpeechUtterance.rate`, the system's normal 0.5) that gives each speed.
    /// The scale is not linear: these were measured on the system's English voice, except 0.75x,
    /// which is the same curve the other way.
    public static let listenRates: [Double: Float] = [0.75: 0.43, 1: 0.5, 1.25: 0.54, 1.5: 0.59, 2: 0.67]

    /// The most of a page that is read aloud, in characters: about two hours at normal pace,
    /// longer than any article. Read once, off the main thread, when Listen starts.
    public static let listenMaxPageText = 120_000
    /// The language is recognized from this much of the text read aloud, and believed at 60% or
    /// more; below it, the page's own language reads it.
    public static let listenLanguageSample = 2_000
    public static let listenLanguageConfidence = 0.6
    /// A sentence longer than this is spoken in parts, cut at a space: a list or a table read as
    /// one run-on line would otherwise hold the voice for minutes with no place to skip back to.
    public static let listenMaxSentenceLength = 400
    /// The normal pace in characters a second (about 170 words a minute), for the lock screen's
    /// progress and time left: speech has no length until it is spoken, so they are estimated
    /// from the characters still to read.
    public static let listenCharactersPerSecond = 14.5
    /// Back from a paragraph's first sentence goes to the paragraph before; from later in it, to
    /// its start. A sentence is too small a step to find a place by ear, and a time means nothing
    /// in speech.
    public static let listenSkipsByParagraph = true
    /// The place in each page is kept while Plain runs, for this many pages (regular tabs only):
    /// Listen on the same page again goes on where it stopped. Never written to disk, never for a
    /// private page.
    public static let listenRememberedPages = 20
    /// Private pages show this on the lock screen and in Control Center instead of their title and
    /// site: the lock screen is seen by anyone holding the phone.
    public static let listenPrivateTitle = String(localized: "Private Page")
}
