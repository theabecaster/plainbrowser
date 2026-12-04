import BrowserCore
import Foundation
@testable import Storage
import Testing

/// The Downloads list and the favicon cache.
@Suite struct DownloadsFaviconsScenarios {
    @Test func downloadsAndFavicons() async throws {
        let run = try ScenarioRun("DownloadsFavicons")
        let db = run.database, i = run.inputs
        let first = DownloadEntry(
            id: Fixed.id(0x501), fileName: i.text("report final.pdf"), sourceURL: i.url("https://files.example/r.pdf?sig=a%2Fb"),
            bytes: i.value(Int64.max), finishedAt: i.date(Fixed.date(10.0015)))
        let second = DownloadEntry(id: Fixed.id(0x502), fileName: i.text("ünïcode.zip"), sourceURL: nil, bytes: i.value(0), finishedAt: i.date(Fixed.date(5)))
        try await run.step("downloadEntries() empty") { try await db.downloadEntries() }
        try await run.step("saveDownload(first) insert") { try await db.saveDownload(first) }
        try await run.step("saveDownload(second) insert") { try await db.saveDownload(second) }
        var renamed = first
        renamed.fileName = i.text("report final (1).pdf")
        try await run.step("saveDownload(first renamed) update") { try await db.saveDownload(renamed) }
        try await run.step("downloadEntries()") { try await db.downloadEntries() }
        try await run.step("deleteDownloads([second, missing])") { try await db.deleteDownloads(ids: [second.id, Fixed.id(0x5FF)]) }
        try await run.step("deleteDownloads([])") { try await db.deleteDownloads(ids: []) }
        try await run.step("clearDownloads()") { try await db.clearDownloads() }

        let icon = Favicon(host: i.text("WWW.Apple.com"), data: i.blob(Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x01])), updatedAt: i.date(Fixed.date(100)))
        let empty = Favicon(host: i.text("empty.example"), data: i.blob(Data()), updatedAt: i.date(Fixed.date(200)))
        try await run.step("favicon(forHost:) none") { try await db.favicon(forHost: i.text("www.apple.com")) }
        try await run.step("saveFavicon(apple)") { try await db.saveFavicon(icon) }
        try await run.step("saveFavicon(empty data)") { try await db.saveFavicon(empty) }
        var newer = icon
        newer.updatedAt = i.date(Fixed.date(300))
        try await run.step("saveFavicon(apple newer) upsert") { try await db.saveFavicon(newer) }
        try await run.step("favicon(forHost: WWW.APPLE.COM)") { try await db.favicon(forHost: i.text("WWW.APPLE.COM")) }
        try await run.step("favicon(forHost: empty)") { try await db.favicon(forHost: i.text("empty.example")) }
        try await run.step("removeFavicons(updatedBefore: 250)") { try await db.removeFavicons(updatedBefore: i.date(Fixed.date(250))) }
        try await run.step("removeFavicon(forHost: Www.Apple.Com)") { try await db.removeFavicon(forHost: i.text("Www.Apple.Com")) }
        try await run.step("saveFavicon(empty); clearFavicons()") {
            try await db.saveFavicon(empty)
            try await db.clearFavicons()
        }
        try run.finish()
    }
}
