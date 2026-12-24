// The paper frame that opens as the page goes frameless, and closes on the way back
// (docs/decisions.md, "Frameless: the frame opens"): the values Plain decides, each with its reason.
extension FixedChoices {
    /// The way in, as a spring without bounce (seconds): the sides are off the screen about 0.25 s
    /// after the tap. At the bar's own 0.35 the four sides read as one flash on a 60 fps film.
    public static let framelessFoldIn: Double = 0.45
    /// The way back: shorter, since the person asked for the bars.
    public static let framelessFoldBack: Double = 0.35
    /// The paper's width, as a share of the window's shorter side, and its limits in points: inside a
    /// usual page margin, so no letter is ever under it. 11 on an iPhone 17, 16 on an iPad.
    public static let framelessFoldWidth: Double = 0.028
    public static let framelessFoldWidths: ClosedRange<Double> = 10...16
    /// Each side lets go this much of the way after the one before it: about 20 ms apart at the
    /// spring's start, so they are four sheets and not one plate.
    public static let framelessFoldStagger: Double = 0.04
    /// The sides slide in from the window's edges over this part of the way, and out of it on the way
    /// back: a movement at both ends, never a fade. It ends short of 0, so the spring's slow last
    /// points are not paper creeping over the page.
    public static let framelessFoldArrives: ClosedRange<Double> = 0.04...0.2
    /// The first side starts to turn here, before it has come all the way in, so arriving and opening
    /// are one movement. On the way back the last side lies flat here.
    public static let framelessFoldLifts: Double = 0.13
    /// A finger down on the control brings the sides this far: in, and the first one just lifting.
    public static let framelessFoldPressed: Double = 0.2
    /// How fast they come under the finger (seconds): a usual tap lasts 60 to 100 ms.
    public static let framelessFoldPress: Double = 0.2
    /// The way in is over for the hand here: the last side has left the screen.
    public static let framelessFoldClears: Double = 0.86
    /// The frame's strengths. Owner, 2026-12-24: too weak. They were soft taps at 0.4 to 0.6, and a phone
    /// held for reading takes the edge off a tap: below about half strength little is left, and the soft
    /// generator is the dullest of all. So a firmer style and most of its strength.
    ///
    /// The paper lets go: the medium generator, a push and not a click. Above a gesture's threshold
    /// (0.7), which answers a finger that is still down.
    public static let framelessHapticLift = 0.85
    /// The last side clears the screen: the rigid generator, whose edge tells it from the lift. As strong
    /// as the lift, since a crisp tap alone is over in an instant.
    public static let framelessHapticClear = 0.9
    /// The way back's one tap, the frame lying down: medium at its full strength, because it has to say
    /// alone what the way in says in two.
    public static let framelessHapticLand = 1.0
}
