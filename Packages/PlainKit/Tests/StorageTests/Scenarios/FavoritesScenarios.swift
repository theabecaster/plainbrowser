import BrowserCore
import Foundation
@testable import Storage
import Testing

/// Favorites: add, look up, rename, move, remove, and the address bar's favorite matches.
@Suite struct FavoritesScenarios {
    @Test func favorites() async throws {
        let run = try ScenarioRun("Favorites")
        let db = run.database, i = run.inputs
        let a = i.url("https://a.example/one"), b = i.url("https://www.b.example/two?q=1#frag")
        let c = i.url("https://user@c.example/%C3%A9t%C3%A9"), d = i.url("https://xn--caf-dma.example/")
        try await run.step("favorites() empty") { try await db.favorites() }
        try await run.step("addFavorite(a)") { try await db.addFavorite(url: a, title: i.text("Alpha")) }
        try await run.step("addFavorite(b, nil title)") { try await db.addFavorite(url: b, title: nil) }
        try await run.step("addFavorite(c, emoji)") { try await db.addFavorite(url: c, title: i.text("Été 🌞")) }
        try await run.step("addFavorite(d, empty title)") { try await db.addFavorite(url: d, title: i.text("")) }
        try await run.step("addFavorite(a) again") { try await db.addFavorite(url: a, title: i.text("Again")) }
        try await run.step("favorites()") { try await db.favorites() }
        try await run.step("favorite(for: b)") { try await db.favorite(for: b) }
        try await run.step("favorite(for: missing)") { try await db.favorite(for: i.url("https://missing.example/")) }
        let bID = try #require(try await db.favorite(for: b)?.id)
        let cID = try #require(try await db.favorite(for: c)?.id)
        try await run.step("renameFavorite(b)") { try await db.renameFavorite(id: bID, title: i.text("Bravo")) }
        try await run.step("moveFavorite(c, to: 0)") { try await db.moveFavorite(id: cID, to: i.value(0)) }
        try await run.step("moveFavorite(c, to: 99)") { try await db.moveFavorite(id: cID, to: i.value(99)) }
        try await run.step("addressBarCandidates(a)") { try await db.addressBarCandidates(for: i.text("a")).favorites }
        try await run.step("addressBarCandidates(bravo)") { try await db.addressBarCandidates(for: i.text("bravo")).favorites }
        try await run.step("addressBarCandidates(été)") { try await db.addressBarCandidates(for: i.text("ete")).favorites }
        try await run.step("removeFavorite(id: b)") { try await db.removeFavorite(id: bID) }
        try await run.step("removeFavorite(url: a)") { try await db.removeFavorite(url: a) }
        try await run.step("removeFavorite(url: missing)") { try await db.removeFavorite(url: i.url("https://missing.example/")) }
        try await run.step("favorites() after") { try await db.favorites() }
        try run.finish()
    }
}
