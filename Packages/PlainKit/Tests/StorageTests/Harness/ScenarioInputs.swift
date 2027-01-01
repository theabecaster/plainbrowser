import Foundation

/// The values a scenario hands to the API: a pass-through.
final class ScenarioInputs {
    func real(_ value: Double) -> Double { value }
    func text(_ value: String) -> String { value }
    func blob(_ value: Data) -> Data { value }
    func url(_ text: String) -> URL { URL(string: text)! }
    func date(_ value: Date) -> Date { value }
    func value<T>(_ value: T) -> T { value }
}
