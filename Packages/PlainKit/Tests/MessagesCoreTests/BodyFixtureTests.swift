import Foundation
import MessagesCore
import Testing

/// The `media` and `file` body fixtures (docs/messages-fixtures) parse as the protocol says.
@Suite struct BodyFixtureTests {
    @Test func mediaAndFileBodies() throws {
        guard case .media(let items, let text) = try Body.parse(try Fixtures.data("body-media.json")) else {
            Issue.record("not media")
            return
        }
        #expect(items.count == 2 && text == "the trip")
        #expect(items[0].type == .jpeg && items[0].w == 2048 && items[0].thumb != nil)
        #expect(items[1].type == .mp4 && items[1].durationMs == 12_500)
        guard case .file(let file, let caption) = try Body.parse(try Fixtures.data("body-file.json")) else {
            Issue.record("not a file")
            return
        }
        #expect(file.name == "Q3 report.pdf" && file.type == "application/pdf" && file.size == 150_160 && caption == "numbers")
        #expect(BodyKind.file.isMessage && EnvelopeMatrix.allows(kind: .file, envelopeClass: .message, notify: .normal))
        #expect(!EnvelopeMatrix.allows(kind: .file, envelopeClass: .control, notify: .none))
    }
}
