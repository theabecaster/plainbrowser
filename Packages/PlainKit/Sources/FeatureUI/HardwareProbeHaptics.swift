#if os(iOS)
import Soundtrack

/// The phone check's haptic-engine proof (`HardwareProbe.hapticEngineStarts`), for the app's
/// Debug probe window, which does not link Soundtrack itself.
public enum HardwareProbeHaptics {
    public nonisolated static func startEngine() -> Bool { HapticCuePlayer.probeEngineStart() }
}
#endif
