import BrowserCore
import DesignSystem

/// What a hand feels of a sticker. Being put on is the only figure: a flick away is one
/// `Haptic.close`, and falling off by itself is silent, for nobody touched it.
enum NoticeStickerHaptics {
    /// Soft and firm as its first edge touches, crisp and light as its last corner sticks, timed by
    /// the motion's own moments.
    static let press = HapticFigure("noticeSticker", taps: [
        .init(time: NoticeStickerMotion.lands, style: .soft, intensity: FixedChoices.inAppNoticeStickerTouch),
        .init(time: NoticeStickerMotion.stuck, style: .rigid, intensity: FixedChoices.inAppNoticeStickerEdge),
    ])
}
