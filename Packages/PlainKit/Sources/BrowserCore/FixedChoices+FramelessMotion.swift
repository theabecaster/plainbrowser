// The paper frame that opens as the page goes frameless, and closes on the way back
// (docs/decisions.md, "Frameless: the frame opens"): the values Plain decides, each with its reason.
extension FixedChoices {
    /// The way in, as a spring without bounce (seconds): the sides are off the screen about 0.25 s
    /// after the tap. At the bar's own 0.35 the four sides read as one flash on a 60 fps film.
    public static let framelessFoldIn: Double = 0.45
    /// The way back: shorter, since the person asked for the bars.
    public static let framelessFoldBack: Double = 0.35
    /// The paper's width, as a share of the window's shorter side, and its limits in points: wide
    /// enough to be seen turning, narrow enough to stay in most pages' margins.
    public static let framelessFoldWidth: Double = 0.075
    public static let framelessFoldWidths: ClosedRange<Double> = 28...50
    /// Each side lets go this much of the way after the one before it: about 20 ms apart at the
    /// spring's start, so they are four sheets and not one plate.
    public static let framelessFoldStagger: Double = 0.04
    /// The frame is whole this far into the way: some 30 ms, so it never pops onto the page.
    public static let framelessFoldAppears: Double = 0.06
    /// The way in is over for the hand here: the last side has left the screen.
    public static let framelessFoldClears: Double = 0.86
    /// On the way back the sides lie flat here; the rest is the spring's last point or two.
    public static let framelessFoldLands: Double = 0.05
    /// The paper lets go: low and soft, as private's sheet does.
    public static let framelessHapticLift = 0.4
    /// The last side clears the screen: crisp and light, an end and not a knock.
    public static let framelessHapticClear = 0.5
    /// The way back's one tap: the frame lies down, softer than anything that answers a button.
    public static let framelessHapticLand = 0.6
}
