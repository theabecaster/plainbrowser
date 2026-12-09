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

    /// A group's `read` with the reader's position (protocol §9 `receipt`, group-seen): its
    /// fixture parses, a DM's receipt without `seq` still does, and a `seq` of 0 or on a
    /// `delivered` is malformed.
    @Test func groupReadReceiptBody() throws {
        guard case .receipt(.read, let targets, 41?) = try Body.parse(try Fixtures.data("body-receipt-group.json")) else {
            Issue.record("not a group read")
            return
        }
        #expect(targets.count == 2)
        let dm = #"{"t":"receipt","state":"read","targets":["01a23e59-d788-77ed-85e7-19a7d552df44"]}"#
        guard case .receipt(.read, _, nil) = try Body.parse(Data(dm.utf8)) else { Issue.record("a DM's read"); return }
        let target = #""targets":["01a23e59-d788-77ed-85e7-19a7d552df44"]"#
        #expect(throws: BodyError.malformed) { try Body.parse(Data(#"{"t":"receipt","state":"read","seq":0,\#(target)}"#.utf8)) }
        #expect(throws: BodyError.malformed) { try Body.parse(Data(#"{"t":"receipt","state":"delivered","seq":4,\#(target)}"#.utf8)) }
        #expect(throws: BodyError.malformed) { try Body.parse(Data(#"{"t":"receipt","state":"read","seq":-4,\#(target)}"#.utf8)) }
        // Still a control, `notify` none, as every receipt.
        #expect(EnvelopeMatrix.allows(kind: .receipt, envelopeClass: .control, notify: .none))
    }

    /// Why the position rides on `receipt` and is not a kind of its own: a build that does not
    /// know a `t` sent in class `control` parses it as unknown, the matrix lets it through, and
    /// it is stored as a message ("Update Plain to see this message.", MessagesEngine+Apply's
    /// `.unknown` case). A build before positions reads this receipt as any `read`: the unknown
    /// member is ignored.
    @Test func olderBuildsReadThePositionAsAPlainRead() throws {
        #expect(try Body.parse(Data(#"{"t":"seen","seq":7}"#.utf8)) == .unknown(kind: "seen"))
        #expect(EnvelopeMatrix.allows(kind: nil, envelopeClass: .control, notify: .none))
    }
}
