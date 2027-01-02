#if canImport(UIKit)
import BrowserCore
import Foundation
import Testing
import UIKit
import WebKit
@testable import WebEngine

/// The fixtures in Fixtures/Wallet are made for these tests (unsigned, and signed with a throwaway
/// self-signed certificate). PassKit refuses any pass not signed through Apple, so the engine tests
/// read them with the stand-in reader (`WalletPassReader.standIn`) and check PassKit's refusal on
/// its own.
///
/// Holds `canAddPasses` open until the test lets it answer.
@MainActor
private final class AskGate {
    private(set) var isWaiting = false
    private var waiter: CheckedContinuation<Void, Never>?

    func wait() async {
        isWaiting = true
        await withCheckedContinuation { waiter = $0 }
    }

    func open() {
        waiter?.resume()
        waiter = nil
    }
}

@Suite(.serialized) @MainActor
struct WalletPassTests {
    // MARK: Detection

    @Test func passesAreKnownByTypeOrByNameBehindAGenericType() {
        let url = URL(string: "https://tickets.example/get")!
        #expect(WalletPassRules.isPass(mimeType: "application/vnd.apple.pkpass", filename: nil, url: url))
        #expect(WalletPassRules.isPass(mimeType: "Application/VND.Apple.PKPasses; charset=binary", filename: nil, url: url))
        // The file's name before the address's.
        #expect(WalletPassRules.isPass(mimeType: "application/octet-stream", filename: "Boarding.PKPASS", url: url))
        #expect(WalletPassRules.isPass(mimeType: "application/zip", filename: "family.pkpasses", url: url))
        #expect(WalletPassRules.isPass(mimeType: "binary/octet-stream", filename: nil, url: URL(string: "https://a.example/t/pass.pkpass?x=1")!))
        #expect(WalletPassRules.isPass(mimeType: nil, filename: nil, url: URL(string: "https://a.example/pass.pkpass")!))
        #expect(!WalletPassRules.isPass(mimeType: "application/octet-stream", filename: "report.pdf", url: URL(string: "https://a.example/pass.pkpass")!))
        #expect(!WalletPassRules.isPass(mimeType: "application/octet-stream", filename: nil, url: url))
        // A page at a pass's address (an error page) is a page.
        #expect(!WalletPassRules.isPass(mimeType: "text/html", filename: nil, url: URL(string: "https://a.example/pass.pkpass")!))
        #expect(!WalletPassRules.isPass(mimeType: "text/plain", filename: "pass.pkpass", url: url))
        #expect(!WalletPassRules.isPass(mimeType: "application/pdf", filename: nil, url: url))
    }

    @Test func contentDispositionGivesTheName() {
        let name = WalletPassRules.filename(fromContentDisposition:)
        #expect(name(#"attachment; filename="Boarding Pass.pkpass""#) == "Boarding Pass.pkpass")
        #expect(name("attachment; filename=ticket.pkpass") == "ticket.pkpass")
        #expect(name(#"inline; FILENAME="a;b.pkpass""#) == "a;b.pkpass")
        // RFC 6266: the extended form wins over the plain one.
        #expect(name(#"attachment; filename="fallback.pkpass"; filename*=UTF-8''Billet%20%C3%A9t%C3%A9.pkpass"#) == "Billet été.pkpass")
        #expect(name("attachment") == nil)
        #expect(name(#"attachment; filename="""#) == nil)
        #expect(name(nil) == nil)
    }

    @Test func aPassSavedAsAFileKeepsAPassName() {
        #expect(WalletPassRules.passFilename("ticket", mimeType: "application/vnd.apple.pkpass") == "ticket.pkpass")
        #expect(WalletPassRules.passFilename("family", mimeType: "application/vnd.apple.pkpasses") == "family.pkpasses")
        #expect(WalletPassRules.passFilename("Boarding.PKPASS", mimeType: "application/octet-stream") == "Boarding.PKPASS")
    }

    @Test func aPassInTheMainFrameDownloadsEvenWhereWebKitCouldShowIt() {
        #expect(NavigationRules.responseDecision(
            isMainFrame: true, canShowMIMEType: true, contentDisposition: nil, isWalletPass: true
        ) == .download)
        #expect(NavigationRules.responseDecision(
            isMainFrame: true, canShowMIMEType: false, contentDisposition: nil, isWalletPass: true
        ) == .download)
        // An iframe still downloads only an explicit attachment.
        #expect(NavigationRules.responseDecision(
            isMainFrame: false, canShowMIMEType: false, contentDisposition: nil, isWalletPass: true
        ) == .cancel)
    }

    // MARK: Reading

    @Test func passKitRefusesPassesNotSignedThroughApple() async throws {
        for name in ["unsigned.pkpass", "selfsigned.pkpass", "bundle.pkpasses"] {
            #expect(await WalletPassReader.decode(try Self.fixture(name)) == nil, "\(name)")
        }
        #expect(await WalletPassReader.decode(Data("not a pass".utf8)) == nil)
    }

    /// PassKit is called through the Objective-C runtime, never linked: linked, it costs 50 to 70
    /// ms at launch. PassKit's own error for bytes that are no pass shows that the calls reach it.
    @Test func passKitLoadsOnAskAndAnswersThroughTheRuntime() async throws {
        #expect(await WalletPassKit.load())
        let answer = WalletPassKit.pass(Data("not a pass".utf8))
        #expect(answer.pass == nil)
        #expect(answer.error != nil, "PKPass(data:) was not reached")
        // As the app asks; the simulator's answer is its own.
        _ = WalletPassKit.canAddPasses()
        let sheet = try #require(NSClassFromString("PKAddPassesViewController") as? NSObject.Type)
        #expect(sheet.isSubclass(of: UIViewController.self))
        #expect(sheet.responds(to: NSSelectorFromString("canAddPasses")))
        #expect(sheet.instancesRespond(to: NSSelectorFromString("initWithPasses:")))
        #expect(sheet.instancesRespond(to: NSSelectorFromString("setDelegate:")))
        let delegates = try #require(objc_getProtocol("PKAddPassesViewControllerDelegate"))
        let finish = protocol_getMethodDescription(delegates, NSSelectorFromString("addPassesViewControllerDidFinish:"), false, true)
        #expect(finish.name != nil, "the delegate's method has another name")
    }

    @Test func theStandInReadsPassesAndBundlesByTheirStructure() async throws {
        #expect(await WalletPassReader.readStandIn(try Self.fixture("unsigned.pkpass"))?.count == 1)
        #expect(await WalletPassReader.readStandIn(try Self.fixture("bundle.pkpasses"))?.count == 2)
        #expect(WalletPassReader.bundleEntries(try Self.fixture("bundle.pkpasses"))?.count == 2)
        #expect(WalletPassReader.bundleEntries(try Self.fixture("unsigned.pkpass")) == nil)
        #expect(await WalletPassReader.readStandIn(Data("<html>".utf8)) == nil)
    }

    // MARK: From a page

    @Test func aPassFromAPageGoesToWalletAndLeavesNoFile() async throws {
        let harness = try await Self.harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/page", in: tab)
        _ = try await harness.evaluate("location.href = '/ticket'; 0", in: tab)
        try await waitUntil("wallet sheet") { harness.host.walletOffers.count == 1 }
        #expect(harness.host.walletOffers[0].count == 1)
        try await waitUntil("download end") { !harness.host.endedDownloads.isEmpty }
        #expect(harness.host.endedDownloads[0].state == .inWallet)
        // The address goes back when WebKit reports the stopped navigation, which may come after
        // the sheet.
        try await waitUntil("the page's address") { tab.url == harness.server.url("/page") }
        #expect(tab.loadError == nil)
        #expect(harness.pool.downloads.downloads.isEmpty)
        #expect(Self.files(in: harness).isEmpty)
        #expect(harness.host.closeRequests.isEmpty)
    }

    @Test func anOctetStreamAttachmentNamedAsAPassGoesToWallet() async throws {
        let harness = try await Self.harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/page", in: tab)
        _ = try await harness.evaluate("location.href = '/octet'; 0", in: tab)
        try await waitUntil("wallet sheet") { harness.host.walletOffers.count == 1 }
        #expect(Self.files(in: harness).isEmpty)
    }

    @Test func aBundleOffersEveryPass() async throws {
        let harness = try await Self.harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/page", in: tab)
        _ = try await harness.evaluate("location.href = '/family'; 0", in: tab)
        try await waitUntil("wallet sheet") { harness.host.walletOffers.count == 1 }
        #expect(harness.host.walletOffers[0].count == 2)
    }

    @Test func aDownloadLinkToABlobPassGoesToWallet() async throws {
        let harness = try await Self.harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/blob", in: tab)
        _ = try await harness.evaluate("document.getElementById('save').click(); 0", in: tab)
        try await waitUntil("wallet sheet") { harness.host.walletOffers.count == 1 }
        #expect(Self.files(in: harness).isEmpty)
    }

    @Test func aTabOpenedOnlyForThePassClosesAfterTheSheet() async throws {
        let harness = try await Self.harness()
        defer { harness.cleanUp() }
        harness.host.childContainer = harness.makePane(size: CGSize(width: 390, height: 780))
        let opener = harness.pool.makeTab()
        harness.pool.attach(opener, to: harness.container)
        try await harness.load("/page", in: opener)
        _ = try await harness.evaluate("window.open('/ticket'); 0", in: opener)
        try await waitUntil("child tab") { harness.host.opened.count == 1 }
        let child = harness.host.opened[0].child
        try await waitUntil("wallet sheet") { harness.host.walletOffers.count == 1 }
        try await waitUntil("blank tab closes") { harness.host.closeRequests.first === child }
        #expect(opener.url == harness.server.url("/page"))
    }

    @Test func privateTabsSendPassesToWalletAndKeepNothing() async throws {
        let harness = try await Self.harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab(isPrivate: true)
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/page", in: tab)
        _ = try await harness.evaluate("location.href = '/ticket'; 0", in: tab)
        try await waitUntil("wallet sheet") { harness.host.walletOffers.count == 1 }
        #expect(harness.host.walletOffers[0].download.isPrivate)
        #expect(harness.pool.downloads.downloads.isEmpty)
        #expect(Self.files(in: harness).isEmpty)
    }

    /// A tab opened only for the pass closes, as after the sheet.
    @Test func aPrivateTabsPassIsSavedUnlistedWhileLocked() async throws {
        let harness = try await Self.harness()
        defer { harness.cleanUp() }
        harness.host.childContainer = harness.makePane(size: CGSize(width: 390, height: 780))
        let list = harness.pool.downloads
        list.hidesPrivate = true
        let opener = harness.pool.makeTab(isPrivate: true)
        harness.pool.attach(opener, to: harness.container)
        try await harness.load("/page", in: opener)
        _ = try await harness.evaluate("window.open('/ticket'); 0", in: opener)
        try await waitUntil("download end") { !harness.host.endedDownloads.isEmpty }
        let download = harness.host.endedDownloads[0]
        #expect(harness.host.walletOffers.isEmpty)
        #expect(!download.isUnreadablePass && !download.isWalletPass)
        #expect(list.downloads.isEmpty && list.hidesFiles)
        list.hidesPrivate = false
        #expect(list.downloads.map(\.id) == [download.id])
        #expect(download.fileURL?.lastPathComponent == "ticket.pkpass")
        try await waitUntil("blank tab closes") { harness.host.closeRequests.first === harness.host.opened[0].child }
    }

    /// The real reader refuses an unsigned pass. The download is marked, so its toast says Wallet
    /// couldn't read it.
    @Test func aPassWalletCannotReadIsSavedAsADownload() async throws {
        let harness = try await Self.harness(standIn: false)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/page", in: tab)
        _ = try await harness.evaluate("location.href = '/ticket'; 0", in: tab)
        try await waitUntil("download end") { !harness.host.endedDownloads.isEmpty }
        let download = harness.host.endedDownloads[0]
        guard case .finished(let file) = download.state else {
            Issue.record("state \(download.state)")
            return
        }
        #expect(harness.host.walletOffers.isEmpty)
        #expect(download.isUnreadablePass)
        #expect(!download.isWalletPass)
        #expect(file.lastPathComponent == "ticket.pkpass")
        #expect(harness.pool.downloads.downloads.contains { $0 === download })
        try await waitUntil("the page's address") { tab.url == harness.server.url("/page") }
    }

    /// The first ask loads PassKit, off the main thread.
    @Test func aPassCancelledWhileWalletIsAskedStaysACancelledDownload() async throws {
        let harness = try await Self.harness()
        defer { harness.cleanUp() }
        let gate = AskGate()
        harness.pool.downloads.walletPasses = WalletPassReader(
            canAddPasses: { await gate.wait(); return true },
            read: { _ in WalletPasses(standInCount: 1) }
        )
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/page", in: tab)
        _ = try await harness.evaluate("location.href = '/ticket'; 0", in: tab)
        try await waitUntil("Wallet asked") { gate.isWaiting }
        let download = try #require(harness.pool.downloads.downloads.first)
        download.cancel()
        try await waitUntil("cancelled") { download.state == .cancelled }
        gate.open()
        try await Task.sleep(for: .milliseconds(200))
        #expect(!download.isWalletPass)
        #expect(harness.pool.downloads.downloads.contains { $0 === download })
        #expect(harness.host.walletOffers.isEmpty)
        #expect(Self.files(in: harness).isEmpty)
    }

    /// The window is going.
    @Test func aSheetThatCannotShowSavesThePass() async throws {
        let harness = try await Self.harness()
        defer { harness.cleanUp() }
        harness.host.walletShows = false
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/page", in: tab)
        _ = try await harness.evaluate("location.href = '/ticket'; 0", in: tab)
        try await waitUntil("download end") { !harness.host.endedDownloads.isEmpty }
        #expect(harness.host.endedDownloads[0].fileURL != nil)
        #expect(harness.host.endedDownloads[0].isUnreadablePass)
    }

    // MARK: Helpers

    static func fixture(_ name: String) throws -> Data {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures/Wallet"))
        return try Data(contentsOf: url)
    }

    static func files(in harness: Harness) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: harness.directory.appending(path: "Downloads").path)) ?? []
    }

    static func harness(standIn: Bool = true) async throws -> Harness {
        let pass = try fixture("unsigned.pkpass")
        let bundle = try fixture("bundle.pkpasses")
        let base64 = pass.base64EncodedString()
        let harness = try await Harness { request in
            switch request.path {
            case "/page":
                return .html("<!doctype html><title>Tickets</title><p>Tickets</p>")
            case "/ticket":
                return .data(pass, type: "application/vnd.apple.pkpass")
            case "/octet":
                return .data(pass, type: "application/octet-stream", headers: [
                    "Content-Disposition": #"attachment; filename="boarding.pkpass""#,
                ])
            case "/family":
                return .data(bundle, type: "application/vnd.apple.pkpasses")
            case "/blob":
                return .html("""
                    <!doctype html><title>Blob</title>
                    <a id=save download="ticket.pkpass">Add to Wallet</a>
                    <script>
                    const bytes = Uint8Array.from(atob('\(base64)'), c => c.charCodeAt(0));
                    document.getElementById('save').href = URL.createObjectURL(
                        new Blob([bytes], { type: 'application/vnd.apple.pkpass' }));
                    </script>
                    """)
            default:
                return .notFound
            }
        }
        if standIn { harness.pool.downloads.walletPasses = .standIn }
        return harness
    }
}
#endif
