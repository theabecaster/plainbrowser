import CoreGraphics
import Foundation
import Testing
@testable import WebEngine

/// Pure policy; runs on macOS with `swift test` too.
@Suite struct NavigationRulesTests {
    @Test func schemes() {
        #expect(NavigationRules.schemeKind(of: URL(string: "https://a.example")!) == .web)
        #expect(NavigationRules.schemeKind(of: URL(string: "HTTP://a.example")!) == .web)
        #expect(NavigationRules.schemeKind(of: URL(string: "about:blank")!) == .inPage)
        #expect(NavigationRules.schemeKind(of: URL(string: "blob:https://a.example/1")!) == .inPage)
        #expect(NavigationRules.schemeKind(of: URL(string: "mailto:x@a.example")!) == .external)
        #expect(NavigationRules.schemeKind(of: URL(string: "itms-apps://app")!) == .external)
    }

    @Test func httpKeptAsRequestedOnlyWhereHTTPSCantHelp() {
        func keeps(_ string: String) -> Bool { NavigationRules.keepsHTTPAsRequested(URL(string: string)!) }
        #expect(keeps("http://127.0.0.1:8080/a"))
        #expect(keeps("http://192.168.1.159/"))
        #expect(keeps("http://[::1]:3000/"))
        #expect(keeps("http://localhost/"))
        #expect(keeps("http://printer.local/"))
        #expect(keeps("http://nas/"))
        #expect(keeps("http://example.com:8080/"))
        // Public hosts on the default port still try HTTPS first; HTTPS is never touched.
        #expect(!keeps("http://example.com/"))
        #expect(!keeps("http://example.com:80/"))
        #expect(!keeps("http://1.example.com/"))
        #expect(!keeps("https://127.0.0.1:8443/"))
        #expect(!keeps("https://localhost/"))
    }

    @Test func contentModeFromPaneSize() {
        let mode = { (w: CGFloat, h: CGFloat, wide: Bool) in
            NavigationRules.contentMode(forPaneSize: CGSize(width: w, height: h), widePanesGetDesktop: wide)
        }
        // iPad: a full window, either way up, is desktop; a narrow split is mobile.
        #expect(mode(1032, 1376, true) == .desktop)
        #expect(mode(1376, 1032, true) == .desktop)
        #expect(mode(951, 669, true) == .desktop)
        #expect(mode(475, 669, true) == .mobile)
        #expect(mode(382, 580, true) == .mobile)
        // iPhone, as Safari: mobile everywhere, the Duo's inner screen (both ways up) included.
        #expect(mode(951, 669, false) == .mobile)
        #expect(mode(669, 951, false) == .mobile)
        #expect(mode(382, 580, false) == .mobile)
        #expect(mode(956, 440, false) == .mobile)
    }

    @Test func downloadDecisions() {
        #expect(NavigationRules.isAttachment(contentDisposition: "attachment; filename=a.zip"))
        #expect(NavigationRules.isAttachment(contentDisposition: " Attachment"))
        #expect(!NavigationRules.isAttachment(contentDisposition: "inline; filename=a.pdf"))
        #expect(!NavigationRules.isAttachment(contentDisposition: nil))
        #expect(NavigationRules.responseDecision(isMainFrame: true, canShowMIMEType: true, contentDisposition: nil) == .allow)
        #expect(NavigationRules.responseDecision(isMainFrame: true, canShowMIMEType: false, contentDisposition: nil) == .download)
        #expect(NavigationRules.responseDecision(isMainFrame: false, canShowMIMEType: false, contentDisposition: nil) == .cancel)
        #expect(NavigationRules.responseDecision(
            isMainFrame: false, canShowMIMEType: true, contentDisposition: "attachment"
        ) == .download)
        // A calendar file shown as text by WebKit still goes to its sheet; never from an iframe.
        #expect(NavigationRules.responseDecision(
            isMainFrame: true, canShowMIMEType: true, contentDisposition: nil, isSystemFile: true
        ) == .download)
        #expect(NavigationRules.responseDecision(
            isMainFrame: false, canShowMIMEType: true, contentDisposition: nil, isSystemFile: true
        ) == .allow)
    }

    @Test func sitesAndUniversalLinks() {
        #expect(NavigationRules.siteKey(for: URL(string: "https://www.Example.com/a")!) == "example.com")
        #expect(NavigationRules.isCrossSite(from: URL(string: "https://a.example/1")!, to: URL(string: "https://b.example")!))
        #expect(!NavigationRules.isCrossSite(from: URL(string: "https://www.a.example")!, to: URL(string: "https://a.example/2")!))
        #expect(NavigationRules.isCrossSite(from: nil, to: URL(string: "https://a.example")!))
    }

    @Test func filenames() {
        #expect(NavigationRules.sanitizedFilename("../../etc/passwd") == "_.._etc_passwd")
        #expect(NavigationRules.sanitizedFilename("  .hidden ") == "hidden")
        #expect(NavigationRules.sanitizedFilename("") == "download")
        #expect(NavigationRules.sanitizedFilename("report.pdf") == "report.pdf")
    }

    @Test func errorsThatShowNoPage() {
        #expect(NavigationRules.isSilentError(NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)))
        #expect(NavigationRules.isSilentError(NSError(domain: "WebKitErrorDomain", code: 102)))
        #expect(!NavigationRules.isSilentError(NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)))
        // A certificate code without the server's trust is a plain error.
        #expect(!NavigationRules.isCertificateError(NSError(
            domain: NSURLErrorDomain, code: NSURLErrorServerCertificateUntrusted
        )))
    }

    @Test func rateLimiterSlidesItsWindow() {
        var limiter = RateLimiter(limit: 2, window: .seconds(2))
        let key = UUID()
        let start = ContinuousClock.now
        let answers = [
            limiter.allow(key, at: start),
            limiter.allow(key, at: start + .milliseconds(100)),
            limiter.allow(key, at: start + .milliseconds(200)),
            limiter.allow(UUID(), at: start + .milliseconds(200)),
            limiter.allow(key, at: start + .milliseconds(2_050)),
        ]
        #expect(answers == [true, true, false, true, true])
    }
}
