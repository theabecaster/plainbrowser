#if canImport(UIKit)
import AVFoundation
import BrowserCore
import CoreLocation
import CoreTelephony
import Foundation
import Network
import UIKit

/// What iOS lets Plain use right now: the camera, microphone and location websites ask for,
/// adding to Photos, and cellular data (docs/research/permissions-states.md).
///
/// WebKit itself denies a site's camera, microphone or location request when Plain is off for it
/// in Settings, without asking Plain (its `UserMediaPermissionRequestManagerProxy` and
/// `CoreLocationGeolocationProvider` check the app's authorization first), so the page only sees
/// an error. The pool reads this to know when to listen for such requests
/// (`AccessRequestWatch`), and the shell to say why in one line.
///
/// Read off the main thread after the first frame and each time the app becomes active: a switch
/// can only change in Settings, while Plain is away, or in a system prompt, which also makes the
/// app inactive. Cellular data reports its own changes. Until the first read every feature is
/// `.notDetermined`, which shows nothing.
@MainActor
public final class SystemAccessMonitor {
    public private(set) var access: [SystemFeature: SystemAccess] = [:]
    /// The features whose access changed, after a read.
    public var onChange: (Set<SystemFeature>) -> Void = { _ in }
    /// The device came back online (the network path is satisfied again after it was not): the
    /// shell loads again a page that failed for want of the network.
    public var onReconnect: () -> Void = {}
    private var network = NetworkSnapshot()
    private var started = false
    private var reading: Task<Void, Never>?
    private var observer: (any NSObjectProtocol)?
    private let pathMonitor = NWPathMonitor()
    private var cellularData: CTCellularData?
    private var overrides: [SystemFeature: SystemAccess]
    /// Debug's `-PlainSystemAccessOnReturn`: overrides that apply from the first return to the
    /// app on, as a switch turned off in Settings while Plain was away.
    private var overridesOnReturn: [SystemFeature: SystemAccess] = [:]
    private var backgroundObserver: (any NSObjectProtocol)?

    struct NetworkSnapshot: Sendable, Equatable {
        var cellularDenied = false
        var wifiDenied = false
        var hasWiFi = false
        /// The path is satisfied: some network can carry a request. True until the first answer.
        var isOnline = true
    }

    /// Whether the device has a network now, as the system's path says (true until its first
    /// answer). Debug's `-PlainNetworkPath offline` reports offline, for the offline captures.
    public var isOnline: Bool { !forcesOffline && network.isOnline }
    private var forcesOffline = false

    public init() {
        #if DEBUG
        overrides = Self.debugOverrides(ProcessInfo.processInfo.arguments)
        overridesOnReturn = Self.debugOverrides(ProcessInfo.processInfo.arguments, flag: "-PlainSystemAccessOnReturn")
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "-PlainNetworkPath"), arguments.indices.contains(index + 1) {
            forcesOffline = arguments[index + 1] == "offline"
        }
        #else
        overrides = [:]
        #endif
    }

    isolated deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        if let backgroundObserver { NotificationCenter.default.removeObserver(backgroundObserver) }
        pathMonitor.cancel()
        cellularData?.cellularDataRestrictionDidUpdateNotifier = nil
    }

    /// What iOS allows for `feature`, as last read.
    public func access(_ feature: SystemFeature) -> SystemAccess {
        access[feature] ?? .notDetermined
    }

    /// Why a load failed for want of the network, when it is a switch of Plain's (cellular data
    /// or Wi-Fi off for Plain) rather than the connection itself.
    public var networkBlock: NetworkBlock? {
        if overrides[.cellular]?.isBlocked == true { return .cellularOffForPlain }
        return NetworkBlock.from(
            cellularDenied: network.cellularDenied, wifiDenied: network.wifiDenied,
            cellularRestricted: access(.cellular) == .denied, hasWiFi: network.hasWiFi
        )
    }

    /// Debug's `-PlainSystemAccess cellular=denied`: the error page treats every connection
    /// failure as the network's, as an offline phone with cellular data off for Plain reports it.
    public var simulatesNetworkBlock: Bool { overrides[.cellular]?.isBlocked == true }

    /// Starts following the app becoming active, the network path and cellular data. Call after
    /// the first frame.
    public func start() {
        guard !started else { return }
        started = true
        observer = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        // Both handlers run on other queues: @Sendable, so they don't inherit the main actor.
        pathMonitor.pathUpdateHandler = { @Sendable [weak self] path in
            let snapshot = NetworkSnapshot(
                cellularDenied: path.status != .satisfied && path.unsatisfiedReason == .cellularDenied,
                wifiDenied: path.status != .satisfied && path.unsatisfiedReason == .wifiDenied,
                hasWiFi: path.status == .satisfied && path.usesInterfaceType(.wifi),
                isOnline: path.status == .satisfied
            )
            Task { @MainActor in self?.pathDidChange(snapshot) }
        }
        pathMonitor.start(queue: DispatchQueue(label: "Plain.SystemAccess.path", qos: .utility))
        let cellular = CTCellularData()
        // Called on a queue of Core Telephony's when cellular data is turned on or off for Plain.
        cellular.cellularDataRestrictionDidUpdateNotifier = { @Sendable [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        cellularData = cellular
        if !overridesOnReturn.isEmpty {
            backgroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.overrides.merge(self.overridesOnReturn) { _, later in later }
                    self.overridesOnReturn = [:]
                }
            }
        }
        refresh()
    }

    /// The network path changed: when that changes why pages can't load (Wi-Fi back, cellular
    /// data allowed again), it is reported as a cellular change.
    private func pathDidChange(_ snapshot: NetworkSnapshot) {
        guard snapshot != network else { return }
        let before = networkBlock
        let wasOnline = isOnline
        network = snapshot
        // Exactly one retry: a change of a cellular switch reloads the blocked page itself.
        if networkBlock != before {
            onChange([.cellular])
        } else if !wasOnline, isOnline {
            onReconnect()
        }
    }

    /// A fresh answer the engine read on its own (Save Image reads Photos before it saves).
    func record(_ feature: SystemFeature, _ value: SystemAccess) {
        let value = overrides[feature] ?? value
        guard access(feature) != value else { return }
        access[feature] = value
        onChange([feature])
    }

    /// Reads every feature off the main thread, then reports those that changed.
    public func refresh() {
        reading?.cancel()
        let overrides = overrides
        // Core Telephony's answer is a cached value: read here, so only a plain value crosses over.
        let cellular = cellularData?.restrictedState
        reading = Task { [weak self] in
            let read = await Self.read(cellular: cellular)
            guard let self, !Task.isCancelled else { return }
            let next = read.merging(overrides) { _, override in override }
            let changed = Set(SystemFeature.allCases.filter { (access[$0] ?? .notDetermined) != (next[$0] ?? .notDetermined) })
            access = next
            if !changed.isEmpty { onChange(changed) }
        }
    }

    @concurrent
    nonisolated private static func read(cellular: CTCellularDataRestrictedState?) async -> [SystemFeature: SystemAccess] {
        var result: [SystemFeature: SystemAccess] = [:]
        result[.camera] = map(AVCaptureDevice.authorizationStatus(for: .video))
        result[.microphone] = map(AVCaptureDevice.authorizationStatus(for: .audio))
        // Off the main thread: Core Location warns that this can stall the UI.
        if !CLLocationManager.locationServicesEnabled() {
            result[.location] = .servicesOff
        } else {
            result[.location] = map(CLLocationManager().authorizationStatus)
        }
        result[.photos] = WebViewPool.photosAccess()
        switch cellular {
        case .restricted?: result[.cellular] = .denied
        case .notRestricted?: result[.cellular] = .allowed
        default: result[.cellular] = .notDetermined
        }
        return result
    }

    nonisolated public static func map(_ status: AVAuthorizationStatus) -> SystemAccess {
        switch status {
        case .authorized: .allowed
        case .denied: .denied
        case .restricted: .restricted
        case .notDetermined: .notDetermined
        @unknown default: .notDetermined
        }
    }

    nonisolated static func map(_ status: CLAuthorizationStatus) -> SystemAccess {
        switch status {
        case .authorizedWhenInUse, .authorizedAlways: .allowed
        case .denied: .denied
        case .restricted: .restricted
        case .notDetermined: .notDetermined
        @unknown default: .notDetermined
        }
    }

    #if DEBUG
    /// `-PlainSystemAccess camera=denied,location=servicesOff,cellular=denied`: what iOS reports,
    /// for UI tests and captures of states a simulator can't reach (no camera, no cellular).
    /// Debug builds only; it changes nothing outside the run. `-PlainSystemAccessOnReturn` takes
    /// the same list and applies it once Plain comes back from the background.
    nonisolated static func debugOverrides(
        _ arguments: [String], flag: String = "-PlainSystemAccess"
    ) -> [SystemFeature: SystemAccess] {
        guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else {
            return [:]
        }
        var result: [SystemFeature: SystemAccess] = [:]
        for pair in arguments[index + 1].split(separator: ",") {
            let parts = pair.split(separator: "=").map(String.init)
            guard parts.count == 2, let feature = SystemFeature(rawValue: parts[0]),
                  let access = SystemAccess(rawValue: parts[1]) else { continue }
            result[feature] = access
        }
        return result
    }
    #endif
}
#endif
