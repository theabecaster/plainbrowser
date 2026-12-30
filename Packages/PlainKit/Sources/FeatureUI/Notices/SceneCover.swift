import Foundation
import Observation
#if os(iOS)
import UIKit
#endif

/// Whether another window of Plain's own covers the browser in a scene, keyed by the scene's
/// `ObjectIdentifier`.
///
/// A covered scene is not in front for Notices: nothing under it is acknowledged (`SceneFront`), and no
/// open toast is claimed or shown (`isFreeForNoticeToast`).
@MainActor
@Observable
public final class SceneCover {
    public static let shared = SceneCover()

    /// Which Plain-owned window covers the browser. Tracked per cover, so overlapping windows in the same
    /// scene never clear each other's.
    public enum Cover: Hashable, Sendable {
        case privateShield
        case updateIntro
    }

    private var covers: [ObjectIdentifier: Set<Cover>] = [:]

    public init() {}

    public func isCovered(_ scene: ObjectIdentifier) -> Bool {
        !(covers[scene]?.isEmpty ?? true)
    }

    public func isFront(active: Bool, scene: ObjectIdentifier?) -> Bool {
        guard active, let scene else { return false }
        return !isCovered(scene)
    }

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

    public func set(_ cover: Cover, in scene: UIWindowScene, covered: Bool) {
        set(cover, in: ObjectIdentifier(scene), covered: covered)
    }
    #endif
}
