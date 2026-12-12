import Foundation

/// The name other devices list this one by: its model ("iPhone 17 Pro", "iPad mini"). iOS gives
/// apps only "iPhone" or "iPad" for the device's own name, so four phones would read the same.
/// An identifier missing from the table (a model newer than this build) keeps the generic name.
public enum DeviceModelName {
    /// This device's model name, or `fallback`.
    public static func current(fallback: String) -> String {
        name(forIdentifier: identifier()) ?? fallback
    }

    /// The hardware model identifier ("iPhone18,1"); the simulated one on a simulator.
    static func identifier() -> String {
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return simulated }
        var system = utsname()
        uname(&system)
        return withUnsafeBytes(of: &system.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    static func name(forIdentifier identifier: String) -> String? { names[identifier] }

    /// iPhones by model; iPads by family only, which is short and enough to tell them apart.
    private static let names: [String: String] = {
        var table: [String: String] = [
            "iPhone12,1": "iPhone 11", "iPhone12,3": "iPhone 11 Pro", "iPhone12,5": "iPhone 11 Pro Max", "iPhone12,8": "iPhone SE",
            "iPhone13,1": "iPhone 12 mini", "iPhone13,2": "iPhone 12", "iPhone13,3": "iPhone 12 Pro", "iPhone13,4": "iPhone 12 Pro Max",
            "iPhone14,4": "iPhone 13 mini", "iPhone14,5": "iPhone 13", "iPhone14,2": "iPhone 13 Pro", "iPhone14,3": "iPhone 13 Pro Max",
            "iPhone14,6": "iPhone SE", "iPhone14,7": "iPhone 14", "iPhone14,8": "iPhone 14 Plus",
            "iPhone15,2": "iPhone 14 Pro", "iPhone15,3": "iPhone 14 Pro Max", "iPhone15,4": "iPhone 15", "iPhone15,5": "iPhone 15 Plus",
            "iPhone16,1": "iPhone 15 Pro", "iPhone16,2": "iPhone 15 Pro Max",
            "iPhone17,1": "iPhone 16 Pro", "iPhone17,2": "iPhone 16 Pro Max", "iPhone17,3": "iPhone 16", "iPhone17,4": "iPhone 16 Plus",
            "iPhone17,5": "iPhone 16e",
            "iPhone18,1": "iPhone 17 Pro", "iPhone18,2": "iPhone 17 Pro Max", "iPhone18,3": "iPhone 17", "iPhone18,4": "iPhone Air",
            "iPhone18,5": "iPhone 17e",
            "iPhone19,2": "iPhone 18 Pro", "iPhone19,3": "iPhone 18 Pro Max", "iPhone19,4": "iPhone Duo",
        ]
        let pads: [String: [String]] = [
            "iPad": ["iPad13,18", "iPad13,19", "iPad15,7", "iPad15,8"],
            "iPad mini": ["iPad14,1", "iPad14,2", "iPad16,1", "iPad16,2"],
            "iPad Air": [
                "iPad13,1", "iPad13,2", "iPad13,16", "iPad13,17", "iPad14,8", "iPad14,9", "iPad14,10", "iPad14,11",
                "iPad15,3", "iPad15,4", "iPad15,5", "iPad15,6",
            ],
            "iPad Pro": [
                "iPad13,4", "iPad13,5", "iPad13,6", "iPad13,7", "iPad13,8", "iPad13,9", "iPad13,10", "iPad13,11",
                "iPad14,3", "iPad14,4", "iPad14,5", "iPad14,6", "iPad16,3", "iPad16,4", "iPad16,5", "iPad16,6",
            ],
        ]
        for (name, identifiers) in pads {
            for identifier in identifiers { table[identifier] = name }
        }
        return table
    }()
}
