#if os(iOS)
import BrowserCore
import os
import PerfSignposts
import UIKit

/// The later ask's words and its trip to Settings. It is a row in the empty search field, and the
/// start screen's card when the field is closed: one sentence and one button in
/// place of the start screen's own (`EmptyTabView.Offer`), with a close button. The shell places
/// both when `laterAsk()` says so.
extension DefaultBrowserPrompts {
    public static let cardMessage = String(localized: "Open links from every app in Plain, with blocking on.")
    public static let cardButtonTitle = String(localized: "Set as Default Browser")
    /// The row in the field that sent the person to Settings, once the system said yes.
    public static let doneTitle = String(localized: "Plain is your default")
    public static let cardButtonID = "defaultBrowserCardButton"
    public static let cardCloseID = "defaultBrowserCardClose"

    /// Opens the system's Default Apps settings, where Plain would be picked as the browser, and
    /// asks the system again when Plain comes back (`DefaultBrowserStatus`), so the card goes on
    /// its own once Plain is the default. The ask is kept before Settings opens, since iOS may
    /// say it opened only once Plain is back, and taken away again if it did not.
    @MainActor
    public static func openSettings() {
        let asked = Date.now
        DefaultBrowserStatus.markAskOnReturn(now: asked)
        openDefaultApps { opened in
            if !opened { DefaultBrowserStatus.cancelAskOnReturn(asked) }
        }
    }

    /// A later ask's button, before `openSettings(for:)`: the trip whose answer
    /// (`answer(to:)`) the asking place waits for.
    @MainActor
    public static func beginTrip() -> DefaultBrowserStatus.Trip { DefaultBrowserStatus.beginAskTrip() }

    /// Opens Settings for a later ask, which ends once it opened. Not opened: the ask stays, and
    /// nothing is asked of the system.
    @MainActor
    public static func openSettings(for trip: DefaultBrowserStatus.Trip, notOpened: @escaping @MainActor () -> Void = {}) {
        openDefaultApps { opened in
            guard !opened else { return endAsk() }
            // A second tap's failure takes nothing from the trip the first one made.
            if !trip.isRepeat, let asked = trip.asked { DefaultBrowserStatus.cancelAskOnReturn(asked) }
            notOpened()
        }
    }

    /// Opens the Default Apps list and says whether it opened.
    @MainActor
    static func openDefaultApps(opened: @escaping @MainActor (Bool) -> Void) {
        Signposts.signposter.emitEvent(Signposts.defaultBrowserPrompt)
        #if DEBUG
        // The test stands in for Settings: it leaves Plain and comes back.
        if DefaultBrowserScript.isOn { return opened(true) }
        #endif
        guard let url = URL(string: UIApplication.openDefaultApplicationsSettingsURLString)
            ?? URL(string: UIApplication.openSettingsURLString) else { return opened(false) }
        UIApplication.shared.open(url, options: [:]) { success in opened(success) }
    }

    /// The system's answer to a trip, once Plain is back.
    @MainActor
    public static func answer(to trip: DefaultBrowserStatus.Trip) async -> DefaultBrowserStatus.TripAnswer {
        #if DEBUG
        if DefaultBrowserScript.isOn {
            let reading = DefaultBrowserScript.next()
            return await DefaultBrowserStatus.answer(to: trip, asking: true) { reading }
        }
        #endif
        let app = UIApplication.shared
        return await DefaultBrowserStatus.answer(to: trip, asking: asksSystem()) { DefaultBrowserStatus.systemReading(app) }
    }

    /// Asks the system whether Plain is the default when an answer is due. Called after the launch and on every return to the foreground; cheap when nothing is
    /// due (a few defaults reads).
    @MainActor
    public static func refreshStatusIfDue() async {
        #if DEBUG
        if DefaultBrowserScript.isOn, asksSystem() {
            let reading = DefaultBrowserScript.readings.first ?? .unavailable
            await DefaultBrowserStatus.refreshIfDue(asking: true) { reading }
            return
        }
        #endif
        // `shared` is main-actor; `isDefault(_:)` is nonisolated, so the call itself runs off it.
        let app = UIApplication.shared
        await DefaultBrowserStatus.refreshIfDue(asking: asksSystem()) { DefaultBrowserStatus.systemReading(app) }
    }
}

#if DEBUG
/// `-PlainDefaultBrowserAnswer not,default` (Debug, isolated runs only): what the system says after
/// each trip to Settings from the intro or a later ask (`default`, `not` or `limited`; the last one stays), with
/// Settings never opened. With `-PlainForceDefaultBrowserPrompts`, or with `-PlainDefaultBrowserKept`,
/// where it answers the check after the launch too (`limited` when not given).
enum DefaultBrowserScript {
    fileprivate static var readings: [DefaultBrowserStatus.Reading] = parse(ProcessInfo.processInfo.arguments)

    static var isOn: Bool { !readings.isEmpty }

    static func next() -> DefaultBrowserStatus.Reading {
        readings.count > 1 ? readings.removeFirst() : readings.first ?? .unavailable
    }

    static func parse(_ arguments: [String]) -> [DefaultBrowserStatus.Reading] {
        guard TestIsolation.mode(for: arguments) != .off, let index = arguments.firstIndex(of: "-PlainDefaultBrowserAnswer"),
              index + 1 < arguments.count else { return DefaultBrowserKept.from(arguments) == nil ? [] : [.rateLimited(retry: nil)] }
        return arguments[index + 1].split(separator: ",").map {
            switch $0 {
            case "default": .isDefault
            case "not": .notDefault
            default: .rateLimited(retry: nil)
            }
        }
    }
}
#endif

extension DefaultBrowserStatus {
    /// `UIApplication.isDefault(.webBrowser)`, as a `Reading`. Nonisolated in the SDK: called off
    /// the main thread. It needs the web-browser entitlement, which `asksSystem()` checks first.
    nonisolated static func systemReading(_ app: UIApplication) -> Reading {
        let interval = Signposts.signposter.beginInterval(Signposts.defaultBrowserCheck)
        let reading: Reading
        do {
            reading = try app.isDefault(.webBrowser) ? .isDefault : .notDefault
        } catch let error as UIApplication.CategoryDefaultError where error.code == .rateLimited {
            reading = .rateLimited(retry: error.userInfo[UIApplication.CategoryDefaultError.retryAvailableDateErrorKey] as? Date)
        } catch {
            reading = .unavailable
        }
        Signposts.signposter.endInterval(Signposts.defaultBrowserCheck, interval, "\(String(describing: reading), privacy: .public)")
        return reading
    }
}
#endif
