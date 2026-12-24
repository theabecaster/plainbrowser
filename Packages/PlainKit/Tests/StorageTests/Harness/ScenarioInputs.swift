import Foundation

/// The values a scenario hands to the API. Kept as a pass-through so the scenarios read as they
/// were recorded in step 0; the exactness check they once fed (witnesses for bindings
/// `sqlite3_expanded_sql` can hide) retired with the transcript goldens.
final class ScenarioInputs {
    func real(_ value: Double) -> Double { value }
    func text(_ value: String) -> String { value }
    func blob(_ value: Data) -> Data { value }
    func url(_ text: String) -> URL { URL(string: text)! }
    func date(_ value: Date) -> Date { value }
    func value<T>(_ value: T) -> T { value }
}
