/// When the paper of the frameless mode's motion is made ahead of the push that needs it (docs/decisions.md,
/// "Frameless: the frame opens"). The window as that work needs it: plain values, filled in by the shell.
public struct FramelessPaperMoment: Equatable, Sendable {
    /// Plain is still opening: its splash, its last tabs, the keyboard of its first screen.
    public var isLaunching = false
    /// The bars may go, or have gone.
    public var isNear = true
    /// The page still loads and has drawn nothing.
    public var waitsForPage = false
    /// A finger, or one that has just lifted; a scroll, a swipe, a resize, or the bar on its way.
    public var isMoving = false
    /// The keys are in a field.
    public var isTyping = false
    /// Memory was short a moment ago.
    public var isShortOfMemory = false

    public init() {}

    /// Nothing goes on that the work could disturb.
    public var isQuiet: Bool { isNear && !isLaunching && !waitsForPage && !isMoving && !isTyping && !isShortOfMemory }
}
