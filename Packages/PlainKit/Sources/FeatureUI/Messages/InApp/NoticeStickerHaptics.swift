import BrowserCore
import DesignSystem

/// What a hand feels of a sticker (docs/research/haptics.md, "In-app notices"). Being put on is the
/// only figure: a flick away is one `Haptic.close`, and falling off by itself is silent, for nobody
/// touched it.
nonisolated enum NoticeStickerHaptics {
    /// Soft and firm as its first edge touches, crisp and light as its last corner sticks: the
    /// motion's own moments, so the two cannot drift apart.
    static let press = HapticFigure("noticeSticker", taps: [
        .init(time: NoticeStickerMotion.lands, style: .soft, intensity: FixedChoices.inAppNoticeStickerTouch),
        .init(time: NoticeStickerMotion.stuck, style: .rigid, intensity: FixedChoices.inAppNoticeStickerEdge),
    ])
}
