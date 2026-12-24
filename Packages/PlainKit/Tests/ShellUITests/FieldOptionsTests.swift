#if os(iOS)
import BrowserCore
import DesignSystem
@testable import ShellUI
import Testing
import UIKit

/// The field's trailing options: one rule sizes every disc and glyph, both options keep their
/// places while dictation listens, and a change leaves only what it should.
@MainActor @Suite(.serialized) struct FieldOptionsTests {
    private static let sizes: [UIContentSizeCategory] = [
        .extraSmall, .large, .extraExtraExtraLarge, .accessibilityExtraExtraExtraLarge,
    ]

    @Test(arguments: [CGFloat(44), 48, 56]) func everyGlyphSitsInsideItsDisc(height: CGFloat) {
        for size in Self.sizes {
            let options = FieldOptions()
            options.traitOverrides.preferredContentSizeCategory = size
            options.updateTraitsIfNeeded()
            options.fieldHeight = height
            options.browse.setFace(.init(symbol: "binoculars", isOn: true), animated: false)
            options.mic.setFace(.init(symbol: "mic", isOn: true), animated: false)
            options.show([.browse, .mic], animated: false)
            options.layoutIfNeeded()
            for button in [options.browse, options.mic] {
                button.layoutIfNeeded()
                let disc = button.discFrame
                #expect(disc.width == disc.height)
                #expect(disc.midX == 22 && disc.midY == 22)
                #expect(disc.height <= height - 2 * FieldOptionButton.edgeRoom, "\(size.rawValue): inside the field")
                for glyph in button.glyphSizes {
                    #expect(glyph.width > 0 && (disc.width - glyph.width) / 2 >= 5, "\(size.rawValue): \(glyph) in \(disc)")
                    #expect((disc.height - glyph.height) / 2 >= 5, "\(size.rawValue): \(glyph) in \(disc)")
                }
            }
            #expect(options.browse.discFrame.size == options.mic.discFrame.size, "a pair")
        }
    }

    @Test func listeningKeepsBothPlaces() {
        let pill = AddressPill(frame: CGRect(x: 0, y: 0, width: 288, height: 48))
        pill.setEditing(true)
        pill.setAccessory(.options(mic: .resting, browse: true, armed: false))
        pill.layoutIfNeeded()
        let options = pill.fieldOptions
        let places = [options.mic.center, options.browse.center]
        let room = pill.textField.editingRect(forBounds: pill.textField.bounds)
        pill.setAccessory(.options(mic: .listening, browse: true, armed: true))
        pill.layoutIfNeeded()
        #expect([options.mic.center, options.browse.center] == places)
        #expect(options.mic.face.isOn && options.browse.face.isOn)
        #expect(pill.textField.editingRect(forBounds: pill.textField.bounds) == room, "the text keeps its room")
        #expect(room.width > 120, "room for the words on the narrowest phone: \(room.width)")
    }

    @Test func stoppingWithWordsLeavesClearAndARestingMicrophone() {
        let pill = AddressPill(frame: CGRect(x: 0, y: 0, width: 340, height: 48))
        pill.setEditing(true)
        pill.setAccessory(.options(mic: .listening, browse: true, armed: false))
        pill.setAccessory(.clear)
        #expect(pill.fieldOptions.shown == [.clear])
        #expect(!pill.fieldOptions.mic.face.isOn, "it does not come back listening")
        #expect(pill.fieldOptions.mic.accessibilityLabel == String(localized: "Dictate"))
    }

    @Test func browseTurnedOffWhileTypingLeavesOff() {
        let pill = AddressPill(frame: CGRect(x: 0, y: 0, width: 340, height: 48))
        pill.setEditing(true)
        pill.setAccessory(.options(mic: nil, browse: true, armed: true))
        pill.setAccessory(.clear)
        #expect(!pill.fieldOptions.browse.face.isOn)
        #expect(pill.fieldOptions.browse.accessibilityValue == nil)
    }

    /// The outline gives way exactly where the circle has come, and nowhere else.
    @Test func theCircleAndTheOutlineShareOneEdge() {
        guard !Motion.prefersCrossfade else { return }
        let options = FieldOptions()
        options.show([.browse], animated: false)
        options.layoutIfNeeded()
        #expect(options.browse.radii == [0, 0])
        options.browse.setFace(.init(symbol: "binoculars", isOn: true), animated: false)
        #expect(options.browse.radii == [options.browse.discFrame.width / 2, options.browse.discFrame.width / 2])
        options.browse.setFace(.init(symbol: "binoculars"), animated: false)
        #expect(options.browse.radii == [0, 0])
    }

    @Test func aPrivateTabsTextStartsAfterItsHand() {
        let pill = AddressPill(frame: CGRect(x: 0, y: 0, width: 340, height: 48))
        pill.setEditing(true)
        let field = pill.textField
        field.leftView = UIView(frame: CGRect(x: 0, y: 0, width: 30, height: 30))
        field.leftViewMode = .always
        pill.setAccessory(.clear)
        pill.layoutIfNeeded()
        let hand = field.leftViewRect(forBounds: field.bounds)
        for rect in [field.textRect(forBounds: field.bounds), field.editingRect(forBounds: field.bounds)] {
            #expect(rect.minX >= hand.maxX && rect.maxX <= field.bounds.maxX - 44, "\(rect) beside \(hand)")
        }
    }

    @Test func onlyWhatShowsTakesATouch() {
        let options = FieldOptions()
        options.show([.clear], animated: false)
        options.layoutIfNeeded()
        #expect(options.point(inside: CGPoint(x: 66, y: 22), with: nil))
        #expect(!options.point(inside: CGPoint(x: 22, y: 22), with: nil), "the text's")
        #expect(options.clearText.alpha == 1 && options.mic.alpha == 0 && options.browse.alpha == 0)
        options.show([], animated: false)
        #expect(!options.point(inside: CGPoint(x: 66, y: 22), with: nil))
        #expect(options.room == 0)
    }

    @Test func clearEmptiesTheFieldAndSaysSo() {
        let pill = AddressPill(frame: CGRect(x: 0, y: 0, width: 340, height: 48))
        pill.textField.text = "trail shoes"
        pill.setAccessory(.clear)
        var changes = 0
        pill.textField.addAction(UIAction { _ in changes += 1 }, for: .editingChanged)
        pill.fieldOptions.clearText.sendActions(for: .touchUpInside)
        #expect(pill.textField.text == "")
        #expect(changes == 1)
    }
}
#endif
