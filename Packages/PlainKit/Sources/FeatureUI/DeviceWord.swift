#if os(iOS)
import UIKit

/// The word for the device in a sentence: "iPad" on an iPad, "iPhone" elsewhere.
@MainActor
enum DeviceWord {
    static var name: String { UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone" }
}
#endif
