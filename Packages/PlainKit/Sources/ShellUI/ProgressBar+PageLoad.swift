#if canImport(UIKit)
import BrowserCore
import DesignSystem

extension ProgressBar {
    /// A page's load: it creeps while the server is quiet (`FixedChoices.progressCreep`).
    static func pageLoad() -> ProgressBar {
        let creep = FixedChoices.progressCreep
        return ProgressBar(creep: Creep(interval: creep.interval, quiet: creep.quiet, ceiling: creep.ceiling, step: creep.step))
    }
}
#endif
