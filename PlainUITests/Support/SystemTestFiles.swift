import Foundation

/// The test server's calendar file, contact card and 3D model (`/special`), for
/// WebContentTests. The same files as WebEngineTests' SystemFileTests.
enum SystemTestFiles {
    static let event = Data("""
        BEGIN:VCALENDAR\r
        VERSION:2.0\r
        BEGIN:VEVENT\r
        UID:1@plain\r
        SUMMARY:Plain launch party\r
        LOCATION:1 Infinite Loop\\, Cupertino\r
        DTSTART:20270303T230000Z\r
        DTEND:20270304T010000Z\r
        END:VEVENT\r
        END:VCALENDAR\r

        """.utf8)
    static let twoEvents = Data(String(decoding: event, as: UTF8.self)
        .replacingOccurrences(of: "END:VEVENT\r\n", with: "END:VEVENT\r\nBEGIN:VEVENT\r\nDTSTART:20270304T170000Z\r\nEND:VEVENT\r\n").utf8)
    static let card = Data("BEGIN:VCARD\r\nVERSION:3.0\r\nN:Lovelace;Ada;;;\r\nFN:Ada Lovelace\r\nORG:Plain\r\nTEL;TYPE=CELL:+1 415 555 0132\r\nEND:VCARD\r\n".utf8)
    /// A one-cube USD scene zipped as a `.usdz` (`usdzip`, Xcode's tools).
    static let model = Data(base64Encoded: "UEsDBAoAAAAAADUEiV1R1EXosAAAALAAAAAJABkAY3ViZS51c2RhhhkVAAAAAAAAAAAAAAAAAAAAAAAAAAAAACN1c2RhIDEuMAooCiAgICBkZWZhdWx0UHJpbSA9ICJDdWJlIgogICAgbWV0ZXJzUGVyVW5pdCA9IDEKICAgIHVwQXhpcyA9ICJZIgopCgpkZWYgQ3ViZSAiQ3ViZSIKewogICAgZG91YmxlIHNpemUgPSAwLjIKICAgIGNvbG9yM2ZbXSBwcmltdmFyczpkaXNwbGF5Q29sb3IgPSBbKDEsIDAuNiwgMC4yNCldCn0KUEsBAgAACgAAAAAANQSJXVHUReiwAAAAsAAAAAkAGQAAAAAAAAAAAAAAAAAAAGN1YmUudXNkYYYZFQAAAAAAAAAAAAAAAAAAAAAAAAAAAABQSwUGAAAAAAEAAQBQAAAA8AAAAAAA")!
}
