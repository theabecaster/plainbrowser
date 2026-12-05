import BrowserCore
import Foundation
@testable import Storage
import Testing

/// The reading list: saving (with and without a copy), reading, searching, marking and removing.
@Suite struct ReadingListScenarios {
    @Test func readingList() async throws {
        let run = try ScenarioRun("ReadingList")
        let db = run.database, i = run.inputs
        let a = i.url("https://news.example/story/1"), b = i.url("https://www.blog.example/post?id=2#top")
        let copy = i.blob(Data(#"{"title":"Story","text":"Long text"}"#.utf8))
        try await run.step("readingList() empty") { try await db.readingList() }
        try await run.step("hasUnreadReadingList() empty") { try await db.hasUnreadReadingList() }
        try await run.step("saveForLater(a with copy)") {
            try await db.saveForLater(
                SavedPage(url: a, title: i.text("Story"), siteName: i.text("News"), excerpt: i.text("An excerpt ✨"), copy: copy, copyLength: i.value(1_234)),
                at: i.date(Fixed.date(10)))
        }
        try await run.step("saveForLater(b without copy)") {
            try await db.saveForLater(SavedPage(url: b, title: nil), at: i.date(Fixed.date(20.0006)))
        }
        try await run.step("readingListItem(for: a)") { try await db.readingListItem(for: a) }
        try await run.step("marks(for: a)") { try await db.marks(for: a) }
        try await run.step("readingList()") { try await db.readingList() }
        try await run.step("readingList(matching: story)") { try await db.readingList(matching: i.text("story")) }
        try await run.step("readingList(matching: blog.ex)") { try await db.readingList(matching: i.text("blog.ex"), limit: i.value(5)) }
        try await run.step("savedCopy(for: a)") { try await db.savedCopy(for: a) }
        try await run.step("savedCopy(for: b)") { try await db.savedCopy(for: b) }
        try await run.step("addressBarCandidates(story).saved") { try await db.addressBarCandidates(for: i.text("story")).saved }
        let aID = try #require(try await db.readingListItem(for: a)?.id)
        try await run.step("setReadingListItemRead(a)") { try await db.setReadingListItemRead(id: aID, at: i.date(Fixed.date(30))) }
        try await run.step("setReadingListItemRead(a, nil)") { try await db.setReadingListItemRead(id: aID, at: nil) }
        try await run.step("markReadingListRead(url: b)") { try await db.markReadingListRead(url: b, at: i.date(Fixed.date(40))) }
        try await run.step("markReadingListRead(url: b) again") { try await db.markReadingListRead(url: b, at: i.date(Fixed.date(50))) }
        try await run.step("hasUnreadReadingList()") { try await db.hasUnreadReadingList() }
        try await run.step("saveForLater(a) again, no copy: keeps the copy") {
            try await db.saveForLater(SavedPage(url: a, title: i.text("Story v2")), at: i.date(Fixed.date(60)))
        }
        try await run.step("removeReadingListItem(a)") { try await db.removeReadingListItem(id: aID) }
        try await run.step("removeFromReadingList(url: b)") { try await db.removeFromReadingList(url: b) }
        try await run.step("removeFromReadingList(url: missing)") { try await db.removeFromReadingList(url: i.url("https://none.example/")) }
        try run.finish()
    }
}
