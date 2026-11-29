import CoreGraphics

/// The Stem mark's proportions, in the icon's own units (Brand/tools/gen_icon.py): the one place
/// every drawing of the mark takes its size from. The intro's animated mark (`StemGeometry`,
/// layers on the 1024 canvas) and the start screen's spinnable mark (`MarkView`, a 600 x 620 box)
/// are two drawings of it, with their own motion and gradients; they agree on the box they fit
/// into a view, so a view sized for one fits the other.
public nonisolated enum MarkGeometry {
    /// The ring's outer radius.
    public static let outer: CGFloat = 300
    /// How far the stem drops below the ring.
    public static let stemDrop: CGFloat = 20
    /// The mark's own box: the ring and the stem's drop.
    public static let box = CGSize(width: 2 * outer, height: 2 * outer + stemDrop)
    /// Width over height of the box.
    public static let aspect: CGFloat = box.width / box.height
}
