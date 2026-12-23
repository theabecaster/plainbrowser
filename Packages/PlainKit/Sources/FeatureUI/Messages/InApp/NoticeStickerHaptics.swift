import BrowserCore
import Soundtrack

/// What a hand feels of a sticker (docs/research/haptics.md, "In-app notices"). Being pressed on
/// is the only figure: a flick away is one `Haptic.close`, and falling off by itself is silent, for
/// nobody touched it.
nonisolated enum NoticeStickerHaptics {
    /// Firm and a little soft as it touches, sharper as its last edge sticks: the motion's own
    /// moments, so the two cannot drift apart.
    static func press(_ motion: NoticeStickerMotion) -> HapticCue {
        let touch = FixedChoices.inAppNoticeStickerTouch, edge = FixedChoices.inAppNoticeStickerEdge
        return HapticCue("noticeSticker", taps: [
            .init(time: NoticeStickerMotion.contact, intensity: touch.intensity, sharpness: touch.sharpness),
            .init(time: motion.lastEdgeSticks, intensity: edge.intensity, sharpness: edge.sharpness),
        ])
    }
}
