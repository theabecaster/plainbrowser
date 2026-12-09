import Foundation

/// The help this build ships (`scripts/help-build.sh` writes `Resources/help.json`).
public enum TeamHelpResource {
    /// The bundled help's bytes; read off the main thread. Nil when the build has none.
    nonisolated public static func data() -> Data? {
        Bundle.module.url(forResource: "help", withExtension: "json").flatMap { try? Data(contentsOf: $0) }
    }
}
