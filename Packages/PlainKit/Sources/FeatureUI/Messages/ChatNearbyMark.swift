#if os(iOS)
import BrowserCore
import DesignSystem
import SwiftUI
import UIKit

/// People Nearby's mark on a conversation's avatar (docs/research/nearby.md, "In a conversation"):
/// People Nearby's own waves (`Glyph.looking`) in white on an accent plate, ringed in the screen's
/// ground, at the avatar's lower trailing corner. A DM's other person near: the plate. A group:
/// the plate with how many are near once two are ("2"), so it reads the same from one to many.
/// It never takes room: it sits over the avatar's corner, so nothing moves when it comes or goes.
final class ChatNearbyMark: UIView {
    /// The plate's height: half the header's 32 pt avatar, so it reads as the avatar's, not a
    /// button of its own.
    static let height: CGFloat = 16
    /// The ring of ground around the plate, so it lifts off any photo.
    static let ring: CGFloat = 1.5

    private let plate = UIView()
    private let glyph = UIImageView(image: UIImage(glyph: .looking))
    private let count = UILabel()
    private var widthConstraint: NSLayoutConstraint?
    private(set) var shown = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        backgroundColor = Palette.background
        layer.cornerRadius = (Self.height + Self.ring * 2) / 2
        layer.cornerCurve = .continuous
        plate.backgroundColor = Palette.accent
        plate.layer.cornerRadius = Self.height / 2
        plate.layer.cornerCurve = .continuous
        glyph.tintColor = .white
        glyph.preferredSymbolConfiguration = GlyphSize.plate(diameter: Double(Self.height)).configuration
        glyph.contentMode = .center
        glyph.setContentHuggingPriority(.required, for: .horizontal)
        // A fixed plate: the number keeps its size at every text size (Dynamic Type grows the
        // name beside it, and the avatar does not grow either).
        count.font = .monospacedDigitSystemFont(ofSize: 10, weight: .bold)
        count.textColor = .white
        count.isHidden = true
        count.setContentHuggingPriority(.required, for: .horizontal)
        let row = UIStackView(arrangedSubviews: [count, glyph])
        row.spacing = 1
        row.alignment = .center
        for view in [plate, row] {
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        addSubview(plate)
        plate.addSubview(row)
        let width = widthAnchor.constraint(equalToConstant: Self.height + Self.ring * 2)
        widthConstraint = width
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height + Self.ring * 2),
            width,
            plate.topAnchor.constraint(equalTo: topAnchor, constant: Self.ring),
            plate.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.ring),
            plate.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.ring),
            plate.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.ring),
            row.centerXAnchor.constraint(equalTo: plate.centerXAnchor),
            row.centerYAnchor.constraint(equalTo: plate.centerYAnchor),
        ])
        alpha = 0
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// How many are near: 0 hides it, 1 is the plate, 2 or more the plate with the number (a
    /// group only passes more than 1). Arriving, it grows out of the corner (`Motion.content`);
    /// leaving, it fades and shrinks a little (`Motion.quick`). Reduce Motion: a crossfade.
    func show(_ value: Int, animated: Bool) {
        let value = max(0, value)
        guard value != shown else { return }
        let was = shown
        shown = value
        let text = value > 1 ? "\(value)" : nil
        let width = Self.width(for: text, label: count)
        guard animated, window != nil else {
            count.text = text
            count.isHidden = text == nil
            widthConstraint?.constant = width
            isHidden = value == 0
            alpha = value == 0 ? 0 : 1
            transform = .identity
            return
        }
        if was == 0 {
            // Arriving: the right size at once, then out of the corner.
            count.text = text
            count.isHidden = text == nil
            widthConstraint?.constant = width
            superview?.layoutIfNeeded()
            isHidden = false
            if !Motion.prefersCrossfade { transform = CGAffineTransform(scaleX: 0.4, y: 0.4) }
            Motion.animate(Motion.content, crossfading: self) {
                self.alpha = 1
                self.transform = .identity
            }
        } else if value == 0 {
            Motion.animate(Motion.quick, crossfading: self) {
                self.alpha = 0
                if !Motion.prefersCrossfade { self.transform = CGAffineTransform(scaleX: 0.7, y: 0.7) }
            } completion: {
                guard self.shown == 0 else { return }
                self.isHidden = true
                self.transform = .identity
            }
        } else {
            // One more or one fewer: the number changes in place and the plate fits it.
            UIView.transition(with: count, duration: Motion.crossfadeDuration, options: .transitionCrossDissolve) {
                self.count.text = text
                self.count.isHidden = text == nil
            }
            Motion.animate(Motion.content, crossfading: self) {
                self.widthConstraint?.constant = width
                self.superview?.layoutIfNeeded()
            }
        }
    }

    private static func width(for text: String?, label: UILabel) -> CGFloat {
        guard let text else { return height + ring * 2 }
        let digits = (text as NSString).size(withAttributes: [.font: label.font as Any]).width
        let glyphWidth = height * GlyphSize.plateShare * 1.3
        return ceil(max(height, digits + glyphWidth + 1 + 7)) + ring * 2
    }
}

/// The same mark in SwiftUI rows (the Info sheet's members): the plate only, for one person.
struct ChatNearbyPlate: View {
    var body: some View {
        Image(systemName: Glyph.looking.rawValue)
            .font(.system(size: ChatNearbyMark.height * GlyphSize.plateShare, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: ChatNearbyMark.height, height: ChatNearbyMark.height)
            .background(Circle().fill(Color(Palette.accent)))
            .padding(ChatNearbyMark.ring)
            .background(Circle().fill(Color(Palette.background)))
            .accessibilityHidden(true)
    }
}
#endif
