import BrowserCore
import DesignSystem

extension SummaryStage {
    /// The haptic a summary or Browse for Me run ends with when it moves from `old` to this stage:
    /// success the first time it is done, the warning the first time it fails, else nothing.
    public func outcomeHaptic(after old: SummaryStage) -> Haptic? {
        guard !old.isFinished else { return nil }
        switch self {
        case .done: return .success
        case .failed: return .failed
        case .searching, .reading, .writing: return nil
        }
    }
}
