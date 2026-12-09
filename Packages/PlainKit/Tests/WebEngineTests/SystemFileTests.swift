#if canImport(UIKit)
@testable import BrowserCore
import Foundation
import Testing
import UIKit
import WebKit
@testable import WebEngine

/// Calendar files, contact cards and 3D models from pages go to the system's sheet for them, the
/// way Wallet passes go to Wallet (docs/decisions.md, "Calendar, contact and AR files").
@Suite(.serialized) @MainActor
struct SystemFileTests {
    nonisolated static let event = Data("""
        BEGIN:VCALENDAR\r
        VERSION:2.0\r
        BEGIN:VEVENT\r
        UID:1@plain\r
        SUMMARY:Plain launch\r
        DTSTART:20261210T170000Z\r
        DTEND:20261210T180000Z\r
        END:VEVENT\r
        END:VCALENDAR\r

        """.utf8)
    nonisolated static let twoEvents = Data(String(decoding: event, as: UTF8.self)
        .replacingOccurrences(of: "END:VEVENT\r\n", with: "END:VEVENT\r\nBEGIN:VEVENT\r\nDTSTART:20261211T170000Z\r\nEND:VEVENT\r\n").utf8)
    nonisolated static let card = Data("BEGIN:VCARD\r\nVERSION:3.0\r\nN:Lovelace;Ada;;;\r\nFN:Ada Lovelace\r\nTEL;TYPE=CELL:+1 415 555 0132\r\nEND:VCARD\r\n".utf8)
    /// A one-cube USD scene zipped as a `.usdz` (`usdzip`, Xcode's tools).
    nonisolated static let model = Data(base64Encoded: """
        UEsDBAoAAAAAADUEiV1R1EXosAAAALAAAAAJABkAY3ViZS51c2RhhhkVAAAAAAAAAAAAAAAAAAAAAAAAAAAAACN1c2RhIDEuMAoo\
        CiAgICBkZWZhdWx0UHJpbSA9ICJDdWJlIgogICAgbWV0ZXJzUGVyVW5pdCA9IDEKICAgIHVwQXhpcyA9ICJZIgopCgpkZWYgQ3Vi\
        ZSAiQ3ViZSIKewogICAgZG91YmxlIHNpemUgPSAwLjIKICAgIGNvbG9yM2ZbXSBwcmltdmFyczpkaXNwbGF5Q29sb3IgPSBbKDEs\
        IDAuNiwgMC4yNCldCn0KUEsBAgAACgAAAAAANQSJXVHUReiwAAAAsAAAAAkAGQAAAAAAAAAAAAAAAAAAAGN1YmUudXNkYYYZFQAA\
        AAAAAAAAAAAAAAAAAAAAAAAAAABQSwUGAAAAAAEAAQBQAAAA8AAAAAAA
        """)!

    // MARK: Detection

    @Test func kindsByTypeOrByNameBehindAGenericType() {
        let url = URL(string: "https://example.com/get")!
        #expect(SystemFileRules.kind(mimeType: "text/calendar; charset=utf-8", filename: nil, url: url) == .calendar)
        #expect(SystemFileRules.kind(mimeType: "text/vcard", filename: nil, url: url) == .contact)
        #expect(SystemFileRules.kind(mimeType: "model/vnd.usdz+zip", filename: nil, url: url) == .arModel)
        // Plain text and octet-stream: the name decides, the file's name before the address's.
        #expect(SystemFileRules.kind(mimeType: "text/plain", filename: "Invite.ICS", url: url) == .calendar)
        #expect(SystemFileRules.kind(mimeType: "application/octet-stream", filename: nil, url: URL(string: "https://a.example/ada.vcf?x=1")!) == .contact)
        #expect(SystemFileRules.kind(mimeType: nil, filename: nil, url: URL(string: "https://a.example/chair.usdz")!) == .arModel)
        #expect(SystemFileRules.kind(mimeType: "text/plain", filename: "notes.txt", url: URL(string: "https://a.example/a.ics")!) == nil)
        // A page at such an address (an error page) is a page.
        #expect(SystemFileRules.kind(mimeType: "text/html", filename: nil, url: URL(string: "https://a.example/a.ics")!) == nil)
        #expect(SystemFileRules.kind(mimeType: "text/plain", filename: nil, url: url) == nil)
    }

    /// A name the server sent is one safe name, whatever it holds.
    @Test func aServersNameIsOneSafeName() {
        for raw in ["../../x.ics", "/tmp/evil.ics", "a\nb.ics", "..", "a\u{0}b.vcf"] {
            let name = SystemFileRules.filename(raw, kind: .calendar, mimeType: "text/calendar")
            #expect(!name.contains("/") && name != ".." && name != ".", "\(raw)")
            #expect(!name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }, "\(raw)")
            #expect((name as NSString).lastPathComponent == name)
        }
        // A long name is cut by bytes, between characters, leaving room for the extension.
        let long = SystemFileRules.filename(String(repeating: "日", count: 90) + ".ics", kind: .calendar, mimeType: nil)
        #expect(long.utf8.count <= 205)
        #expect(long.hasSuffix(".ics"))
    }

    /// `../../x.ics` from the server is saved inside Downloads, never beside it.
    @Test func aTraversingNameStaysInItsFolder() async throws {
        let harness = try await Self.harness()
        defer { harness.cleanUp() }
        harness.host.systemSheetShows = false
        let tab = try await Self.page(in: harness)
        _ = try await harness.evaluate("location.href = '/escape'; 0", in: tab)
        try await waitUntil("download end") { !harness.host.endedDownloads.isEmpty }
        let file = try #require(harness.host.endedDownloads[0].fileURL)
        #expect(file.deletingLastPathComponent().lastPathComponent == "Downloads")
        #expect(!file.lastPathComponent.contains("/"))
        #expect(!FileManager.default.fileExists(atPath: harness.directory.deletingLastPathComponent().appending(path: "x.ics").path))
    }

    @Test func aSavedFileKeepsItsKindsName() {
        #expect(SystemFileRules.filename("invite", kind: .calendar, mimeType: "text/calendar") == "invite.ics")
        #expect(SystemFileRules.filename("Ada.VCF", kind: .contact, mimeType: nil) == "Ada.VCF")
        #expect(SystemFileRules.filename("chair", kind: .arModel, mimeType: "model/vnd.reality") == "chair.reality")
    }

    @Test func aModelIsAZipWhoseFirstFileIsAScene() {
        #expect(SystemFileRules.isModel(header: Self.model.prefix(64), isReality: false))
        #expect(!SystemFileRules.isModel(header: Data("<html>".utf8), isReality: false))
        // A zip of something else is no model, unless it is a Reality file.
        let zip = Data([0x50, 0x4B, 0x03, 0x04] + [UInt8](repeating: 0, count: 22) + [5, 0, 0, 0] + Array("a.txt".utf8))
        #expect(!SystemFileRules.isModel(header: zip, isReality: false))
        #expect(SystemFileRules.isModel(header: zip, isReality: true))
        // A scene with a long name is read whole.
        let name = Array("a-valid-model-with-a-long-scene-name.usdc".utf8)
        let long = Data([0x50, 0x4B, 0x03, 0x04] + [UInt8](repeating: 0, count: 22) + [UInt8(name.count), 0, 0, 0] + name)
        #expect(SystemFileRules.isModel(header: long.prefix(SystemFileRules.modelHeaderBytes), isReality: false))
    }

    /// The frameworks load on the first file and are reached through the runtime, never linked:
    /// the names used are theirs.
    @Test func calendarAndContactsLoadOnAskAndAnswerThroughTheRuntime() async throws {
        #expect(await CalendarKit.load())
        #expect(await ContactsKit.load())
        let cards = try #require(ContactsKit.contacts(Self.card))
        #expect(cards.count == 1)
        #expect(cards[0].value(forKey: "givenName") as? String == "Ada")
        #expect(ContactsKit.contacts(Data("not a card".utf8))?.isEmpty ?? true)
        let draft = try #require(CalendarFile.event(from: Self.event))
        let sheet = try #require(CalendarKit.addSheet(for: draft, delegate: NSObject()))
        let event = try #require(sheet.value(forKey: "event") as? NSObject)
        #expect(event.value(forKey: "title") as? String == "Plain launch")
        #expect(event.value(forKey: "startDate") as? Date == draft.start)
        // A repeat and an alert reach the event too.
        var weekly = draft
        weekly.recurrence = .init(frequency: .weekly, interval: 2, end: .count(4), weekdays: [2, 4])
        weekly.alarmOffsets = [-600]
        weekly.alarmDates = [draft.start.addingTimeInterval(-3_600)]
        let repeating = try #require(CalendarKit.addSheet(for: weekly, delegate: NSObject())?.value(forKey: "event") as? NSObject)
        #expect((repeating.value(forKey: "recurrenceRules") as? [NSObject])?.count == 1)
        let alarms = try #require(repeating.value(forKey: "alarms") as? [NSObject])
        #expect(alarms.count == 2)
        #expect(alarms.contains { $0.value(forKey: "absoluteDate") as? Date == draft.start.addingTimeInterval(-3_600) })
        let contact = try #require(ContactsKit.newContactSheet(for: cards[0], delegate: NSObject()))
        #expect(contact is UINavigationController)
        for (name, selector) in [
            ("EKEventEditViewDelegate", "eventEditViewController:didCompleteWithAction:"),
            ("CNContactViewControllerDelegate", "contactViewController:didCompleteWithContact:"),
        ] {
            let delegates = try #require(objc_getProtocol(name))
            // Required in EventKitUI's protocol, optional in ContactsUI's.
            let found = [true, false].contains { required in
                protocol_getMethodDescription(delegates, NSSelectorFromString(selector), required, true).name != nil
            }
            #expect(found, "\(name)'s method has another name")
        }
    }

    // MARK: From a page

    @Test func anEventGoesToItsSheetAndLeavesNoFile() async throws {
        let harness = try await Self.harness()
        defer { harness.cleanUp() }
        let tab = try await Self.page(in: harness)
        _ = try await harness.evaluate("location.href = '/event'; 0", in: tab)
        try await waitUntil("calendar sheet") { harness.host.systemSheets.count == 1 }
        guard case .calendarEvent(let draft) = harness.host.systemSheets[0].content else {
            Issue.record("not an event: \(harness.host.systemSheets[0].content)")
            return
        }
        #expect(draft.title == "Plain launch")
        try await waitUntil("download end") { !harness.host.endedDownloads.isEmpty }
        #expect(harness.host.endedDownloads[0].state == .handedOff)
        try await waitUntil("the page's address") { tab.url == harness.server.url("/page") }
        #expect(harness.pool.downloads.downloads.isEmpty)
        #expect(Self.files(in: harness, "Downloads").isEmpty)
        try await waitUntil("staging emptied") { Self.files(in: harness, "Partial").isEmpty }
    }

    @Test func aCardServedAsPlainTextGoesToItsSheet() async throws {
        let harness = try await Self.harness()
        defer { harness.cleanUp() }
        let tab = try await Self.page(in: harness)
        _ = try await harness.evaluate("location.href = '/ada.vcf'; 0", in: tab)
        try await waitUntil("contact sheet") { harness.host.systemSheets.count == 1 }
        #expect(harness.host.systemSheets[0].content.kind == .contact)
        #expect(harness.pool.downloads.downloads.isEmpty)
    }

    /// A model stays on disk while AR Quick Look shows it, and goes when it closes.
    @Test func aModelStaysUntilQuickLookCloses() async throws {
        let harness = try await Self.harness()
        defer { harness.cleanUp() }
        harness.host.holdsSystemSheets = true
        let tab = try await Self.page(in: harness)
        _ = try await harness.evaluate("location.href = '/chair.usdz'; 0", in: tab)
        try await waitUntil("AR sheet") { harness.host.systemSheets.count == 1 }
        guard case .arModel(let file) = harness.host.systemSheets[0].content else {
            Issue.record("not a model")
            return
        }
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(file.pathExtension == "usdz")
        #expect(Self.files(in: harness, "Downloads").isEmpty)
        harness.host.closeSystemSheet()
        try await waitUntil("model deleted") { !FileManager.default.fileExists(atPath: file.path) }
    }

    /// What the sheet can't show whole (two events) is saved as a download, as any file.
    @Test func whatTheSheetCannotTakeIsSavedAsADownload() async throws {
        let harness = try await Self.harness()
        defer { harness.cleanUp() }
        let tab = try await Self.page(in: harness)
        _ = try await harness.evaluate("location.href = '/two'; 0", in: tab)
        try await waitUntil("download end") { !harness.host.endedDownloads.isEmpty }
        #expect(harness.host.systemSheets.isEmpty)
        let download = harness.host.endedDownloads[0]
        #expect(download.fileURL?.lastPathComponent == "two.ics")
        #expect(download.systemFile == nil)
        #expect(harness.pool.downloads.downloads.contains { $0 === download })
    }

    /// A page's own blob of a calendar file (made in the page) goes to its sheet too.
    @Test func aBlobCalendarFileGoesToItsSheet() async throws {
        let harness = try await Self.harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/blob", in: tab)
        _ = try await harness.evaluate("document.getElementById('save').click(); 0", in: tab)
        try await waitUntil("calendar sheet") { harness.host.systemSheets.count == 1 }
        #expect(harness.host.systemSheets[0].content.kind == .calendar)
        #expect(Self.files(in: harness, "Downloads").isEmpty)
    }

    /// No sheet can show (the window is going): the file is saved as a download.
    @Test func noSheetSavesTheFile() async throws {
        let harness = try await Self.harness()
        defer { harness.cleanUp() }
        harness.host.systemSheetShows = false
        let tab = try await Self.page(in: harness)
        _ = try await harness.evaluate("location.href = '/event'; 0", in: tab)
        try await waitUntil("download end") { !harness.host.endedDownloads.isEmpty }
        #expect(harness.host.endedDownloads[0].fileURL?.lastPathComponent == "event.ics")
    }

    // MARK: Helpers

    static func page(in harness: Harness) async throws -> Tab {
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/page", in: tab)
        return tab
    }

    static func files(in harness: Harness, _ folder: String) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: harness.directory.appending(path: folder).path)) ?? []
    }

    static func harness() async throws -> Harness {
        try await Harness { request in
            switch request.path {
            case "/page": .html("<!doctype html><title>Events</title><p>Events</p>")
            case "/event": .data(event, type: "text/calendar")
            case "/two": .data(twoEvents, type: "text/calendar")
            case "/ada.vcf": .data(card, type: "text/plain")
            case "/chair.usdz": .data(model, type: "model/vnd.usdz+zip")
            case "/escape": .data(event, type: "text/calendar", headers: ["Content-Disposition": "attachment; filename=\"../../x.ics\""])
            case "/blob": .html("""
                <!doctype html><title>Blob</title>
                <a id=save download="event.ics">Add to Calendar</a>
                <script>
                document.getElementById('save').href = URL.createObjectURL(
                    new Blob([atob('\(event.base64EncodedString())')], { type: 'text/calendar' }));
                </script>
                """)
            default: .notFound
            }
        }
    }
}
#endif
