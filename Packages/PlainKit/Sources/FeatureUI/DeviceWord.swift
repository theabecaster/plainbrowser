#if os(iOS)
import UIKit

/// The word for the device in a sentence: "iPad" on an iPad, "iPhone" elsewhere. Plain runs on
/// both, and App Review reads it on both (store-1-0, 2026-12-09).
@MainActor
enum DeviceWord {
    static var name: String { UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone" }
}
#endif
