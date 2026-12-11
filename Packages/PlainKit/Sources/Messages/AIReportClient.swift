import BrowserCore
import Foundation
import MessagesCore

/// Sends a report of a summary (`POST /v1/ai-reports`; docs/privacy.md, "Reporting a summary").
///
/// **Anonymous, signed in or not.** It goes over its own ephemeral `URLSession`: no cookies, no
/// credentials, no cache and never an `Authorization` header, so a report is never tied to a
/// Passport. The body carries no account or device id. Nothing is retried or kept on the phone:
/// a failure is said on the sheet, which stays for one more try.
public actor AIReportClient {
    private let apiBaseURL: URL
    private let clientHeader: String
    private let session: URLSession

    /// - Parameter protocols: tests answer with a `URLProtocol`.
    public init(apiBaseURL: URL, clientHeader: String, protocols: [AnyClass]? = nil) {
        self.apiBaseURL = apiBaseURL
        self.clientHeader = clientHeader
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.timeoutIntervalForRequest = FixedChoices.aiReportSendTimeout
        configuration.waitsForConnectivity = false
        if let protocols { configuration.protocolClasses = protocols }
        session = URLSession(configuration: configuration)
    }

    /// This build's server (Plain Dev and Debug builds: dev; TestFlight and the App Store: prod),
    /// with the same `Plain-Client` value as Messages.
    public static func live(bundle: Bundle = .main) -> AIReportClient {
        #if DEBUG
        let debug = true
        #else
        let debug = false
        #endif
        let server = FixedChoices.MessagesServer.resolve(bundleID: bundle.bundleIdentifier, isDebugBuild: debug)
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        return AIReportClient(apiBaseURL: server.apiBaseURL, clientHeader: "ios/\(build)/\(MessagesRules.protocolVersion)")
    }

    /// The model's name for the report: "apple-intelligence" and the OS version, as the contract
    /// has it ("gemini-nano 16" on Android).
    public nonisolated static var modelName: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "apple-intelligence \(v.majorVersion).\(v.minorVersion)" + (v.patchVersion > 0 ? ".\(v.patchVersion)" : "")
    }

    /// Sends `report` once. True when the server stored it (or had it already: a repeat of the
    /// same id is answered 200 and changes nothing).
    public func send(_ report: AIReport, id: UUID, reason: AIReportReason, now: Date = Date()) async -> Bool {
        let body = report.body(id: id, reason: reason, model: Self.modelName, createdAt: now)
        guard let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]) else { return false }
        var request = URLRequest(url: apiBaseURL.appendingPathComponent("/v1/ai-reports"))
        request.httpMethod = "POST"
        request.httpBody = data
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(clientHeader, forHTTPHeaderField: "Plain-Client")
        guard let (_, response) = try? await session.data(for: request), let http = response as? HTTPURLResponse else { return false }
        return http.statusCode == 200
    }

    /// A report's id: a UUIDv7, as the server asks.
    public nonisolated static func makeID(now: Date = Date()) -> UUID {
        let id = Identifiers.makeClientID(nowMs: UInt64(max(0, now.timeIntervalSince1970 * 1000)))
        return UUID(uuidString: id.uuidString) ?? UUID()
    }
}
