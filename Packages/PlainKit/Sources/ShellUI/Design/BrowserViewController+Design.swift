#if canImport(UIKit) && DEBUG
import UIKit

/// Design prototypes inside Plain Dev (Debug builds only; nothing of this is in Release): screens
/// built from Plain's own components on fake data, to judge a design on a real screen.
///
/// - `-PlainDesign safety:<screen>`: Messages' safety screens on the preview engine (`SafetyDesign`).
/// - `-PlainDesignDelay <s>`: the wait before the screen shows (default 1).
///
/// Site Comments' prototype lived here until it became the feature; its states are now
/// `-PlainTestComments <state>` (`SiteComments/`).
enum DesignPrototypes {
    static let argument = "-PlainDesign"

    static var request: String? { value(after: argument) }
    static var isRequested: Bool { ProcessInfo.processInfo.arguments.contains(argument) }

    static func value(after argument: String) -> String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: argument), index + 1 < arguments.count,
              !arguments[index + 1].hasPrefix("-") else { return nil }
        return arguments[index + 1]
    }

    static func seconds(after argument: String, default fallback: TimeInterval) -> TimeInterval {
        value(after: argument).flatMap(TimeInterval.init) ?? fallback
    }
}

extension BrowserViewController {
    /// After launch has settled: shows the screen asked for.
    func startDesignIfRequested() {
        guard let request = DesignPrototypes.request, request.hasPrefix("safety:") else { return }
        let delay = DesignPrototypes.seconds(after: "-PlainDesignDelay", default: 1)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            self?.showSafetyDesign(String(request.dropFirst("safety:".count)))
        }
    }
}
#endif
