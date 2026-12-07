#if canImport(UIKit)
import BrowserCore
import Foundation
import Network
import WebKit

/// Debug builds, isolated runs only: `-PlainDemoProxy <port>` sends every page load through an
/// HTTP CONNECT proxy on this Mac's loopback (`scripts/store-site/server.py`), which serves the
/// App Store screenshots' made-up sites (`*.example`) over TLS with a certificate the simulator
/// trusts (`scripts/store-shots.sh`). The pages then read as the real thing: a host in the field,
/// a secure connection. Nothing in a Release build, and nothing without the argument.
enum DemoProxy {
    static func apply(to store: WKWebsiteDataStore) {
        #if DEBUG
        guard TestIsolation.isActive, let port else { return }
        store.proxyConfigurations = [ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: port))]
        #endif
    }

    #if DEBUG
    private static let port: NWEndpoint.Port? = {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-PlainDemoProxy"), index + 1 < arguments.count,
              let value = UInt16(arguments[index + 1]) else { return nil }
        return NWEndpoint.Port(rawValue: value)
    }()
    #endif
}
#endif
