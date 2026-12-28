import XCTest

/// The String Catalog as the build compiles it, read from this bundle's own en.lproj and es.lproj
/// (docs/localization.md): the plural and list forms package tests cannot see, since they run
/// without the catalog. No app launch.
final class CatalogFormsTests: XCTestCase {
    private final class Marker {}

    private func bundle(_ language: String) throws -> Bundle {
        let tests = Bundle(for: Marker.self)
        let path = try XCTUnwrap(tests.path(forResource: language, ofType: "lproj"), "no \(language).lproj in the UI tests' bundle")
        return try XCTUnwrap(Bundle(path: path))
    }

    private func line(_ key: String, _ language: String, _ arguments: CVarArg...) throws -> String {
        let format = try bundle(language).localizedString(forKey: key, value: nil, table: nil)
        return String(format: format, locale: Locale(identifier: language), arguments: arguments)
    }

    func testCountsHaveTheirOneForm() throws {
        XCTAssertEqual(try line("%lld tabs hidden", "en", 1), "1 tab hidden")
        XCTAssertEqual(try line("%lld tabs hidden", "en", 3), "3 tabs hidden")
        XCTAssertEqual(try line("%lld tabs hidden", "es", 1), "1 pestaña oculta")
        XCTAssertEqual(try line("%lld tabs hidden", "es", 3), "3 pestañas ocultas")
        XCTAssertEqual(try line("%lld Favorites", "es", 1), "1 favorito")
        XCTAssertEqual(try line("%lld Favorites", "es", 2), "2 favoritos")
    }

    func testTwoCountsEachTakeTheirForm() throws {
        XCTAssertEqual(try line("%lld Photos, %lld Videos", "en", 1, 2), "1 Photo, 2 Videos")
        XCTAssertEqual(try line("%lld Photos, %lld Videos", "en", 3, 1), "3 Photos, 1 Video")
        XCTAssertEqual(try line("%lld Photos, %lld Videos", "es", 1, 2), "1 foto, 2 videos")
        XCTAssertEqual(try line("%lld Photos, %lld Videos", "es", 3, 1), "3 fotos, 1 video")
    }

    /// A group notice that names this account among others keeps the English order and wording
    /// ("you" where it stands); Spanish marks each name ("a Ben, a ti"), so the sentence brings no "a" of its own.
    func testGroupNoticeNamesYouInPlace() throws {
        func list(_ language: String, _ people: [String?]) throws -> String {
            let names = try people.map { name in
                try name.map { try line("group.list.person", language, $0) } ?? bundle(language).localizedString(forKey: "group.list.you", value: nil, table: nil)
            }
            let formatter = ListFormatter()
            formatter.locale = Locale(identifier: language)
            return formatter.string(from: names) ?? ""
        }
        XCTAssertEqual(try line("group.added.withYou", "en", "Ana", try list("en", [nil, "Ben"])), "Ana added you and Ben.")
        XCTAssertEqual(try line("group.added.withYou", "en", "Ana", try list("en", ["Ben", nil, "Cy"])), "Ana added Ben, you, and Cy.")
        XCTAssertEqual(try line("group.added.withYou", "es", "Ana", try list("es", ["Ben", nil, "Cy"])), "Ana agregó al grupo a Ben, a ti y a Cy.")
        XCTAssertEqual(try line("group.removed.withYou", "es", "Ana", try list("es", [nil, "Ben"])), "Ana quitó del grupo a ti y a Ben.")
    }
}
