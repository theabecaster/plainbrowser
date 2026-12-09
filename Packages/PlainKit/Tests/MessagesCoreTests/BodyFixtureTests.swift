import Foundation
import MessagesCore
import Testing

/// The `media`, `file` and `group_meta` body fixtures (docs/messages-fixtures) parse as the protocol says.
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

    /// The `group_meta` fixtures: a name, a photo (no `name`) and a removal (protocol §9).
    @Test func groupNameAndPhotoBodies() throws {
        guard case .groupMeta(let commit, .name("Climbing Saturdays", of: nil)) = try Body.parse(try Fixtures.data("body-group-name.json")) else {
            Issue.record("not a name")
            return
        }
        guard case .groupMeta(commit, .photo(let ref, let hash, of: nil)) = try Body.parse(try Fixtures.data("body-group-photo.json")) else {
            Issue.record("not a photo")
            return
        }
        #expect(ref.type == .jpeg && ref.w == 320 && ref.h == 320 && ref.size == 32_784 && hash.raw.count == 32)
        guard case .groupMeta(commit, .noPhoto(of: nil)) = try Body.parse(try Fixtures.data("body-group-photo-removed.json")) else {
            Issue.record("not a removal")
            return
        }
        guard case .groupMeta(commit, .photo(_, hash, of: 41)) = try Body.parse(try Fixtures.data("body-group-photo-again.json")) else {
            Issue.record("not a repeat")
            return
        }
        guard case .groupMeta(commit, .name("Climbing Saturdays", of: 17)) = try Body.parse(try Fixtures.data("body-group-name-again.json")) else {
            Issue.record("not a name said again")
            return
        }
        guard case .groupMeta(commit, .wantPhoto) = try Body.parse(try Fixtures.data("body-group-photo-wanted.json")) else {
            Issue.record("not a request")
            return
        }
        // The app's own encoder writes the same members.
        #expect(EnvelopeMatrix.allows(kind: .groupMeta, envelopeClass: .control, notify: .none))
        #expect(!EnvelopeMatrix.allows(kind: .groupMeta, envelopeClass: .message, notify: .normal))
    }
}
