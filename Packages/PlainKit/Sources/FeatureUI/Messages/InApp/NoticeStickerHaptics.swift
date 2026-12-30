import BrowserCore
import DesignSystem

/// Only being put on has a figure: a flick away is one `Haptic.close`, and falling off by itself is
/// silent, for nobody touched it.
enum NoticeStickerHaptics {
    /// Timed by the motion's own moments: its first edge touches, its last corner sticks.
    static let press = HapticFigure("noticeSticker", taps: [
        .init(time: NoticeStickerMotion.lands, style: .soft, intensity: FixedChoices.inAppNoticeStickerTouch),
        .init(time: NoticeStickerMotion.stuck, style: .rigid, intensity: FixedChoices.inAppNoticeStickerEdge),
    ])
}
