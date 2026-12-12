import Foundation
import Observation
#if os(iOS)
import UIKit
#endif

/// Tracks whether another window of Plain's own (the private lock shield, the update intro)
/// covers the browser in a scene, keyed by the scene's `ObjectIdentifier`.
///
/// A covered scene is not in front for Notices: neither the screen nor the banned Passport
/// acknowledges entries under it (`SceneFront`), and no open toast is claimed or shown
/// (`isFreeForNoticeToast`). Only the shell writes to it.
@MainActor
@Observable
public final class SceneCover {
    public static let shared = SceneCover()

    /// Which Plain-owned window covers the browser in a scene. Tracked per cover so overlapping
    /// windows in the same scene never clear each other's cover.
    public enum Cover: Hashable, Sendable {
        case privateShield
        case updateIntro
    }

    private var covers: [ObjectIdentifier: Set<Cover>] = [:]

    public init() {}

    /// Whether any Plain-owned window currently covers `scene`.
    public func isCovered(_ scene: ObjectIdentifier) -> Bool {
        !(covers[scene]?.isEmpty ?? true)
    }

    /// Whether `scene` is in front: active and not covered by another Plain window.
    public func isFront(active: Bool, scene: ObjectIdentifier?) -> Bool {
        guard active, let scene else { return false }
        return !isCovered(scene)
    }

    /// Records or clears `cover` in `scene`. Only the shell writes to this.
    public func set(_ cover: Cover, in scene: ObjectIdentifier, covered: Bool) {
        var current = covers[scene] ?? []
        let changed: Bool
        if covered {
            changed = current.insert(cover).inserted
        } else {
            changed = current.remove(cover) != nil
        }
        guard changed else { return }
        if current.isEmpty {
            covers.removeValue(forKey: scene)
        } else {
            covers[scene] = current
        }
    }

    #if os(iOS)
    /// Whether any Plain-owned window currently covers `scene`. Touches `covers` even when
    /// `scene` is nil so an Observation watch still wakes if a cover changes later.
    public func isCovered(_ scene: UIWindowScene?) -> Bool {
        let current = covers
        guard let scene else { return false }
        return !(current[ObjectIdentifier(scene)]?.isEmpty ?? true)
    }

    /// Records or clears `cover` in `scene`. Only the shell writes to this.
    public func set(_ cover: Cover, in scene: UIWindowScene, covered: Bool) {
        set(cover, in: ObjectIdentifier(scene), covered: covered)
    }
    #endif
}
