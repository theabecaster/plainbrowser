#if canImport(UIKit)
import BrowserCore
import DesignSystem
import UIKit
import WebEngine

/// A tab's site icon (the strip, the sidebar, a split's entry, the switcher's cards): the favicon
/// once the site has one, the site's first letter until then or when it has none.
///
/// The icon is drawn in its own shape, with no tile or box behind it, as Safari and Chrome draw
/// theirs (docs/decisions.md, "Site icons in their own shape"). A full square keeps its corners
/// softly rounded and a hairline at its own edge; a shape on a clear ground is drawn as it is. Only
/// a one-tone mark that would vanish on this view's ground gets a small plate in the opposite tone
/// (`SiteIconBacking`): a black logo in dark appearance or a private list, a white logo by day.
/// The letter sits on a faint plate of the same size, so it reads as a mark, not as text.
///
/// The view keeps its `side` for the cells' layout; what it draws is centered in it. The icon
/// arrives decoded at its exact pixel size (`SideTabsDataSource.icon`); this view only assigns it.
/// An icon already in memory is assigned in the same pass as the row, so a row never shows its
/// letter first; one that has to be read fades in over the letter.
final class SiteIconView: UIView {
    private let plate = UIView()
    private let imageView = UIImageView()
    private let letter = UILabel()
    private let symbol = UIImageView()
    private let iconSide: CGFloat
    /// The plate's side: the icon and a margin around it, never more than the view.
    private let plateSide: CGFloat

    /// What is shown, or being loaded: a new site or a new revision of its icon starts a load.
    private struct Shown: Equatable {
        /// The tab: another tab's row never keeps this one's icon (another profile's tab on the
        /// same site has its own).
        var tab: UUID
        var site: String?
        var revision: Int
        var isPrivate: Bool
        var pixelSize: Int
    }
    private var shown: Shown?
    private var style: SiteIconStyle?
    private var load: Task<Void, Never>?

    /// - Parameters:
    ///   - side: the view's side in its cell's layout.
    ///   - iconSide: the icon's side inside it.
    init(side: CGFloat, iconSide: CGFloat) {
        self.iconSide = iconSide
        let margin = max(2, (iconSide * CGFloat(FixedChoices.siteIconPlateMargin)).rounded())
        plateSide = min(side, iconSide + margin * 2)
        super.init(frame: CGRect(x: 0, y: 0, width: side, height: side))
        isUserInteractionEnabled = false

        plate.layer.cornerCurve = .continuous
        plate.layer.cornerRadius = (plateSide * CGFloat(FixedChoices.siteIconCornerShare)).rounded()
        addSubview(plate)

        imageView.contentMode = .scaleAspectFit
        imageView.layer.cornerRadius = (iconSide * CGFloat(FixedChoices.siteIconCornerShare)).rounded()
        imageView.layer.cornerCurve = .continuous
        imageView.alpha = 0
        addSubview(imageView)

        // The site's letter in New York, the face of Plain's titles.
        let size = (iconSide * 0.74).rounded()
        let base = UIFont.systemFont(ofSize: size, weight: .semibold)
        letter.font = base.fontDescriptor.withDesign(.serif).map { UIFont(descriptor: $0, size: size) } ?? base
        letter.textAlignment = .center
        letter.textColor = Palette.inkSecondary
        addSubview(letter)

        symbol.contentMode = .center
        symbol.tintColor = Palette.inkSecondary
        symbol.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: size, weight: .medium)
        addSubview(symbol)

        applyGround()
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self, PrivateLook.self]) { (view: SiteIconView, _) in
            view.applyGround()
        }
        registerForTraitChanges([UITraitDisplayScale.self]) { (view: SiteIconView, _) in
            // Another screen's scale: the icon is decoded again at its pixels.
            view.shown = nil
            view.applyGround()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let side = min(iconSide, bounds.width)
        imageView.frame = centered(side)
        plate.frame = centered(min(plateSide, bounds.width))
        letter.frame = bounds
        symbol.frame = bounds
    }

    private func centered(_ side: CGFloat) -> CGRect {
        CGRect(x: ((bounds.width - side) / 2).rounded(), y: ((bounds.height - side) / 2).rounded(), width: side, height: side)
    }

    /// The icon's pixel size at this view's scale.
    var pixelSize: Int { Int((iconSide * max(1, traitCollection.displayScale)).rounded()) }

    /// Shows `item`'s site: its icon from `source`, else its letter.
    func show(_ item: TabGalleryItem, from source: any SideTabsDataSource) {
        let pixelSize = pixelSize
        let next = Shown(tab: item.id, site: item.host, revision: item.faviconRevision, isPrivate: item.isPrivate, pixelSize: pixelSize)
        guard next != shown else { return }
        let sameSite = shown?.tab == next.tab && shown?.site == next.site && shown?.isPrivate == next.isPrivate
        shown = next
        load?.cancel()
        load = nil
        if let icon = source.cachedIcon(for: item, pixelSize: pixelSize) {
            set(icon.image, style: icon.style, animated: false)
            return
        }
        // The same site's icon changed: the old one stays until the new one is decoded.
        if !(sameSite && style != nil) { showLetter(host: item.host, isPrivate: item.isPrivate, isBlank: item.url == nil) }
        guard item.url != nil else { return }
        load = Task { [weak self] in
            let icon = await source.icon(for: item, pixelSize: pixelSize)
            guard let self, !Task.isCancelled, self.shown == next else { return }
            self.load = nil
            if let icon {
                self.set(icon.image, style: icon.style, animated: self.window != nil)
            } else if self.style != nil {
                self.showLetter(host: item.host, isPrivate: item.isPrivate, isBlank: false)
            }
        }
    }

    /// Shows an icon its owner loaded (the switcher's cards), or the site's letter without one.
    func show(icon image: UIImage?, style: SiteIconStyle?, host: String?, isPrivate: Bool, isBlank: Bool, animated: Bool = false) {
        load?.cancel()
        load = nil
        shown = nil
        if let image {
            set(image, style: style ?? .tile, animated: animated)
        } else {
            showLetter(host: host, isPrivate: isPrivate, isBlank: isBlank)
        }
    }

    private func showLetter(host: String?, isPrivate: Bool, isBlank: Bool) {
        style = nil
        imageView.image = nil
        imageView.alpha = 0
        if let first = TabGalleryItem.siteName(of: host)?.first ?? host?.first {
            letter.text = String(first).uppercased()
            symbol.image = nil
        } else {
            letter.text = nil
            // A New Tab (no address yet) is a search waiting to start: the magnifier, the start
            // screen's main action. A private tab keeps its mark.
            let name = isPrivate ? Glyph.privateBrowsing.rawValue : isBlank ? "magnifyingglass" : "globe"
            symbol.image = UIImage(symbol: name)
        }
        letter.alpha = 1
        symbol.alpha = 1
        applyGround()
    }

    private func set(_ image: UIImage, style: SiteIconStyle, animated: Bool) {
        let hadIcon = self.style != nil
        self.style = style
        imageView.image = image
        let changes = {
            self.imageView.alpha = 1
            self.letter.alpha = 0
            self.symbol.alpha = 0
            self.applyGround()
        }
        // The letter gives way to the icon in a short crossfade; nothing moves.
        if animated, !hadIcon {
            UIView.animate(
                withDuration: Motion.crossfadeDuration, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState],
                animations: changes
            )
        } else {
            UIView.performWithoutAnimation(changes)
        }
    }

    /// What is behind the icon on this view's ground (its appearance: a private list is drawn
    /// dark): nothing, a contrast plate for a one-tone mark that would vanish, or the letter's
    /// faint plate. A full square gets a hairline at its own edge and nothing else.
    private func applyGround() {
        let onDark = traitCollection.userInterfaceStyle == .dark
        var fill: UIColor?
        switch style {
        case nil:
            // The letter's plate; a symbol (New Tab, a private tab, no host) stands alone.
            fill = letter.text != nil ? Palette.iconLetterFill : nil
        case let style?:
            switch SiteIconBacking.backing(for: style, onDarkGround: onDark) {
            case .none: fill = nil
            case .light: fill = Palette.iconTileForDarkMark
            case .dark: fill = Palette.iconTileForLightMark
            }
        }
        plate.backgroundColor = fill
        plate.isHidden = fill == nil
        // Rounded corners and the hairline belong to a full square: a shape on a clear ground is
        // its own outline.
        let square = style == .tile
        imageView.clipsToBounds = square
        imageView.layer.borderWidth = square ? 1 / max(1, traitCollection.displayScale) : 0
        imageView.layer.borderColor = square ? Palette.iconTileEdge.resolvedColor(with: traitCollection).cgColor : nil
    }

    #if DEBUG
    /// The plate as drawn, for tests: nil when nothing is behind the icon.
    var debugPlateColor: UIColor? { plate.isHidden ? nil : plate.backgroundColor?.resolvedColor(with: traitCollection) }
    #endif
}
#endif
