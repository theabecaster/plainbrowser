#if os(iOS)
import BrowserCore
import Foundation
import Messages
import UIKit

extension NoticesCenter {
    /// The app's one center, over Messages' session. Debug builds with `-PlainNotices <scenario>`
    /// read the made-up server instead (`NoticesFixtures`), for captures and UI tests.
    public static func live(messages: MessagesService) -> NoticesCenter {
        #if DEBUG
        if let fixture = fixture() { return fixture }
        #endif
        let center = NoticesCenter(
            client: NoticesClient(transport: messages), isOnline: { NetworkPath.shared.isUsable },
            inFront: { UIApplication.shared.applicationState == .active }, defaults: TestIsolation.defaults
        )
        center.flushDrafts(on: [UIApplication.didEnterBackgroundNotification, UIApplication.willResignActiveNotification])
        return center
    }

    #if DEBUG
    private static let releaseNotification = "dev.plain.noticesRelease"
    private static var fixtureCenter: NoticesCenter?
    private static var fixtureTransport: NoticesFixtureTransport?
    private static var fixtureLeaving: (any NSObjectProtocol)?

    /// One center per process for `-PlainNotices <scenario>`: the shell and a scripted Passport
    /// (`-PlainPassport`) share it, and so the made-up server's state.
    static func fixture() -> NoticesCenter? {
        if let fixtureCenter { return fixtureCenter }
        guard let scenario = NoticesFixtures.requested else { return nil }
        let transport = NoticesFixtureTransport(scenario: scenario)
        let center = NoticesCenter(
            client: NoticesClient(transport: transport), inFront: { UIApplication.shared.applicationState == .active }
        )
        fixtureCenter = center
        fixtureTransport = transport
        // The made-up server hears Plain leave the front (an answer "at the next open").
        fixtureLeaving = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { _ in Task { await transport.server.leftTheFront() } }
        let observer = Unmanaged.passUnretained(center).toOpaque()
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), observer, { _, _, _, _, _ in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let transport = NoticesCenter.fixtureTransport else { return }
                        Task { await transport.server.releaseHeldReads() }
                    }
                }
            }, Self.releaseNotification as CFString, nil, .deliverImmediately
        )
        return center
    }
    #endif
}

extension NoticesCenter.Toast {
    /// The toast's words (design §3): "Plain removed your comment on example.com".
    public var message: String { NoticeWording.toast(kind, host: host) }
    /// Its one button: Show, which opens Notices.
    public static var button: String { NoticeWording.show }
}
#endif
