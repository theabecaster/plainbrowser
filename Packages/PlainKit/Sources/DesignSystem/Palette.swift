#if canImport(UIKit)
import UIKit

/// The "Paper & Lagoon" colors (Brand/identity.md) and the semantic colors features use. Features
/// never hard-code a color: they take one from here. Defined in code, not an asset catalog, so
/// reading one at launch costs no bundle lookup.
public enum Palette {
    // MARK: Brand

    /// Lagoon Blue, the tint for controls and links; Coal's ink inside what is private
    /// (`PrivateLook`).
    public static let accent = UIColor(regular: lagoon, private: coalInk)
    /// Lagoon Blue itself, whatever the view (the brand's gradients).
    public static let lagoon = UIColor(rgb: 0x2973FF)
    /// Words on a button filled with `accent`: white on Lagoon, black on Coal's ink.
    public static let onAccent = UIColor(regular: .white, private: coalDeep)
    /// Shallows Mint, the light end of the focus rim and progress gradient.
    public static let mint = UIColor(rgb: 0x33DBC7)
    /// Curl Coral, used sparingly: the one thing that matters on screen (the progress bar's tip).
    public static let coral = UIColor(rgb: 0xFF6E5E)

    /// The app mark's colors (Brand/identity.md), for the mark drawn in the app: the start screen
    /// and a new tab's card.
    public enum Mark {
        /// The paper ring.
        public static let paper = UIColor(rgb: 0xFFF6E6)
        /// The dawn sky, top to horizon.
        public static let sky: [UIColor] = [UIColor(rgb: 0x3A2FCF), UIColor(rgb: 0x3F86FF), UIColor(rgb: 0xFFC08E)]
        /// The planet, rim to depth, and its thin atmosphere line.
        public static let planet: [UIColor] = [UIColor(rgb: 0x1B2A8F), UIColor(rgb: 0x121552)]
        public static let atmosphere = UIColor(rgb: 0x9CFFE8)
        /// The ring's shadow on the page under it.
        public static let shadow = UIColor(rgb: 0x0A2133)
        /// The coral fold, crease to free edge.
        public static let fold: [UIColor] = [UIColor(rgb: 0xFFB096), UIColor(rgb: 0xFF9174), UIColor(rgb: 0xFF6E5E), UIColor(rgb: 0xEC4A57)]
        /// The fold's contact shadow on the paper, as the icon has it.
        public static let foldShade = UIColor(rgb: 0x7A2E22)
    }

    /// The start screen's quiet dawn: the background warming toward Lagoon at the bottom, behind
    /// the mark.
    public static let startGlow = UIColor(
        light: UIColor(rgb: 0x33DBC7, alpha: 0.16), dark: UIColor(rgb: 0x3A2FCF, alpha: 0.28)
    )
    /// What dims the page behind the tab gallery's blur, as the app switcher dims the Home Screen.
    public static let galleryDim = UIColor(rgb: 0x0A2133, alpha: 0.42)

    // MARK: Surfaces

    /// The window background: Paper in light mode, Deep Lagoon in dark mode.
    /// The app's launch screen color (`LaunchBackground` in Plain/Assets.xcassets) must match it,
    /// so the launch screen hands over to the first frame without a flash.
    public static let background = UIColor(light: UIColor(rgb: 0xFFF6E6), dark: UIColor(rgb: 0x0A2133))

    /// Something that sits on the background: a favorite's tile, a pressed row.
    /// Lifted Coal inside what is private.
    public static let surface = UIColor(regular: UIColor(light: .white, dark: UIColor(rgb: 0x16344A)), private: coalLifted)

    /// The tint mixed into Liquid Glass on floating controls: Paper's warmth in light, Deep
    /// Lagoon's navy in dark. Light enough that the glass still refracts and blurs the page and
    /// shows its specular rim (owner, 2026-11-27: "more Apple-glass-like", keeping Plain's
    /// colors); the soft ground under each control (`ChromeScrim`) keeps the host legible over
    /// body text scrolling underneath. Was 0.88 / 0.84, which read as a paper fill.
    public static let glassTint = UIColor(
        light: UIColor(rgb: 0xFFF6E6, alpha: 0.55), dark: UIColor(rgb: 0x16344A, alpha: 0.6)
    )

    /// The tint of a glass card of sentences by the bar (the Dark Pages suggestion): firmer than
    /// `glassTint`, whose light glass suits a capsule's one word on its scrim but leaves a
    /// sentence near 4:1 over a white page by night. Words on it keep 4.5:1 over any page
    /// (`InkContrastTests`); it looks as the card did before the capsules' glass lightened.
    public static let cardGlassTint = UIColor(
        light: UIColor(rgb: 0xFFF6E6, alpha: 0.88), dark: UIColor(rgb: 0x16344A, alpha: 0.84)
    )

    /// The tint of the glass band across the top of a wide screen (the Duo's inner screen) behind
    /// the floating controls and, while reading, under the host: the same colors as `glassTint`,
    /// a little lighter, so the capsules on it read as their own layer, as Safari's do on its band.
    public static let bandGlassTint = UIColor(
        light: UIColor(rgb: 0xFFF6E6, alpha: 0.3), dark: UIColor(rgb: 0x16344A, alpha: 0.42)
    )

    /// A lighter tint for glass that floats over the Paper background itself (the tab gallery's
    /// bar), where the full `glassTint` doubles the Paper and reads as gold.
    public static let glassTintOnPaper = UIColor(
        light: UIColor(rgb: 0xFFFFFF, alpha: 0.35), dark: UIColor(rgb: 0x16344A, alpha: 0.45)
    )

    /// The search field's glass (`glassTint`) as it looks on the sheet, without the glass: stands in
    /// for it while the glass changes mode (`AddressPill.coverWithMode`).
    public static let fieldOnSheet = UIColor(light: UIColor(rgb: 0xFCF4E2), dark: UIColor(rgb: 0x092031))

    // MARK: Private browsing: Coal

    // Private reads at a glance by three things that are not colour alone: the chrome turns to
    // Coal (black paper, in a light app and a dark one), the private mark and the word
    // "Private" lead the address, and the shown side of the Private | Tabs switch is filled in
    // Coal's ink. Owner, 2026-12-26: "replace that green with just black textured with the paper
    // texture". Neutral in every step: no navy (the dark app), no brown, no green, no regular
    // mint-to-blue rim. On black a deeper step cannot be seen, so what stands on Coal is lifted
    // (docs/decisions.md, "Private in black paper").

    /// Coal: black paper, the ground of everything private.
    public static let coal = UIColor(rgb: 0x121212)
    /// Coal a step lifted: a card or the tab on screen, on Coal.
    public static let coalLifted = UIColor(rgb: 0x2C2C2C)
    /// Half that step: the address capsule and the floating buttons on Coal.
    public static let coalRaised = UIColor(rgb: 0x212121)
    /// The deepest black: words on Coal's ink, and the foot of the private mark's window.
    public static let coalDeep = UIColor(rgb: 0x0C0C0C)
    /// The ink on Coal: a pale paper white, neutral. The private mark, the word "Private", the filled Private
    /// side. 8:1 or more on the private glass over any page.
    public static let coalInk = UIColor(rgb: 0xECECEC)
    /// Text and hairlines on Coal, thinned as Paper's cream is by night: that cream turns brown on black.
    public static let coalPaper = UIColor(rgb: 0xF4F4F4)
    /// The underside of a folded sheet of Coal, crease to free edge.
    public static let coalUnderside: [UIColor] = [UIColor(rgb: 0x565656), UIColor(rgb: 0x303030)]

    /// A live glyph on the private (Coal) glass: the bar's buttons and the pill's Reload and
    /// Stop. Pure white, fixed: the glass picks its content's style from the page behind it, and a
    /// glyph left to it drew dark or dimmed on the private glass. Only white itself keeps its full
    /// light there under Increase Contrast: any other light came out a fifth dimmer.
    /// 10:1 or more on it over any page, with or without Increase Contrast.
    public static let privateGlyph = UIColor.white

    /// A bar glyph that cannot act right now, on the private (Coal) glass: about half of a live
    /// glyph's light. Plainly dimmer than a live one, and still a chevron you can read (6:1 on
    /// Coal): a dimmed Back alone in its capsule must not look like empty glass.
    public static let privateGlyphDimmed = privateGlyph.withAlphaComponent(0.55)

    /// The glass tint of the chrome while a private tab is on screen, in both appearances, drawn with the
    /// dark style (light text and glyphs), as Safari darkens its bar. Dark glass hardly shows a
    /// lighter tint (measured: this one draws 17, 0x3A3A3A 18.5), so the step it should show is made by
    /// `privateGlassLift`. Text on it is 10:1 or more over a white page.
    public static let privateGlassTint = coalRaised.withAlphaComponent(0.96)

    /// The same on the switcher's paper, where the glass draws darker: with the bar's tint its three
    /// capsules came out at 18, the ground's own light.
    public static let privateGlassTintOnPaper = UIColor(rgb: 0x3A3A3A, alpha: 0.96)

    /// What lifts that glass to the raised step on screen (about 33): without it the capsule sank into
    /// the paper and into a black page.
    public static let privateGlassLift = UIColor.white.withAlphaComponent(0.065)

    /// The line at that glass's edge (`Glass.setPrivateEdge`): it stands out on a black page, and is lost
    /// in the capsule's own dark edge on a white one.
    public static let privateGlassEdge = coalPaper.withAlphaComponent(0.24)

    /// The top band's private tint: Coal itself, so the band and the sidebar beside it are one
    /// sheet and the capsules on it, a step lifted, read as their own layer; drawn dark like them
    /// (`TopBand.setPrivate`). Solid: at 0.94 a white page washed it out beside the sidebar.
    public static let privateBandGlassTint = coal
    /// What brings the band up to Coal on screen: its glass draws Coal's tint as pure black (measured on
    /// the Duo: 0), a hole beside the paper under it.
    public static let privateBandLift = UIColor.white.withAlphaComponent(0.07)

    /// The Duo outer screen's side bar in a private tab (`VerticalBarGround`) where it is
    /// flat: Coal. Its veil is the textured `Paper.privateBackground`.
    public static let privateBarGround = coal

    /// The private mark on the private glass and the start screen: Coal's ink.
    public static let privateAccent = coalInk

    /// The selected Private side of the Private | Tabs switch: a capsule of Coal's ink with
    /// `privateSelectionInk` on it (12:1).
    public static let privateSelection = coalInk
    /// A private tab's title in the strip while it is not on screen: the live glyph's light at 80%
    /// on Coal (10:1), a step over the secondary ink.
    public static let privateInactiveTitle = privateGlyph.withAlphaComponent(0.8)
    /// The text on `privateSelection`.
    public static let privateSelectionInk = coalDeep

    /// The tab switcher's selected Tabs segment (on the always-dark gallery) and the text on it.
    public static let galleryModeLight = UIColor(rgb: 0xF4F1EA)
    public static let galleryModeInk = UIColor(rgb: 0x0A2133)

    /// The background of what is private and drawn dark (the gallery's private list, the private
    /// start screen, the sidebar in private): Coal, a step deeper than the glass. In a light app
    /// the strip behind the status bar takes the light step: a neutral pale grey.
    public static let privateBackground = UIColor(light: UIColor(rgb: 0xE8E8E8), dark: coal)

    /// The search sheet's card in a private tab: Coal over the blur, drawn dark (opaque under
    /// Increase Contrast), so the field, the rows and the dark keyboard read as one private surface.
    public static let privateSheetTint = UIColor.anyThread { traits in
        UIColor(rgb: 0x121212, alpha: traits.accessibilityContrast == .high ? 1 : 0.96)
    }

    /// The private start screen's glow: Coal's ink, low at the bottom.
    public static let privateGlow = coalInk.withAlphaComponent(0.05)

    /// Lagoon Blue for text and symbols on glass: in dark mode a lighter step of the same blue,
    /// so labels keep their contrast on the dark glass.
    public static let accentOnGlass = UIColor(regular: UIColor(light: lagoon, dark: UIColor(rgb: 0x8DB6FF)), private: coalInk)

    /// Lagoon Blue for an action's words on a glass card (the Dark Pages suggestion's Turn On):
    /// 4.5:1 or more on the card's glass whatever page is behind it. A step deeper than
    /// `accentOnGlass` by day (Lagoon is 3.9:1 on paper glass), a step lighter by night (the
    /// glass over a white page lifts toward the blue).
    public static let accentTextOnGlass = UIColor(light: UIColor(rgb: 0x1A52D0), dark: UIColor(rgb: 0xB3CEFF))

    /// Lagoon Blue as a filled button's ground under white words: one step deeper (`#2366F0`),
    /// 5.0:1 with white in both modes, where Lagoon itself gives 4.2:1.
    public static let accentFill = UIColor(rgb: 0x2366F0)

    /// The soft shadow under tab cards, so they lift off the Paper background.
    public static let floatingShadow = UIColor(light: UIColor(rgb: 0x0A2133), dark: .black)

    /// A row or button under the finger.
    public static let pressed = UIColor(
        regular: UIColor(light: UIColor(rgb: 0x2973FF, alpha: 0.10), dark: UIColor(rgb: 0x2973FF, alpha: 0.22)),
        private: coalInk.withAlphaComponent(0.16)
    )

    /// What dims the page and the bar under the sidebar's drawer (portrait), so the drawer reads as
    /// a layer over them: Deep Lagoon, lighter than the gallery's dim.
    public static let drawerScrim = UIColor(
        regular: UIColor(light: UIColor(rgb: 0x0A2133, alpha: 0.22), dark: UIColor(rgb: 0x000000, alpha: 0.4)),
        private: UIColor(rgb: 0x000000, alpha: 0.44)
    )

    // MARK: Tab plates

    /// The plate under a tab that is not on screen, in the strip and in the sidebar's titled rows:
    /// a veil of the card's color, so each tab reads as its own thing on the glass over any page
    /// (owner, on the Duo: "non-selected tabs [...] are just part of the whole bar"). Half the
    /// card's weight: the tab on screen stays the one solid card.
    public static let tabPlate = UIColor(light: UIColor(rgb: 0xFFFFFF, alpha: 0.5), dark: UIColor(rgb: 0x16344A, alpha: 0.55))
    /// A private tab's plate: Coal lifted, as its glass (the private list is drawn dark).
    public static let privateTabPlate = UIColor(light: UIColor(rgb: 0xE8E8E8, alpha: 0.85), dark: coalLifted.withAlphaComponent(0.55))
    /// The hairline around a tab's plate: it keeps the plate's edge over a white page or a dark one.
    public static let tabPlateEdge = UIColor(
        regular: UIColor(light: UIColor(rgb: 0x0A2133, alpha: 0.12), dark: UIColor(rgb: 0xFFF6E6, alpha: 0.14)),
        private: coalPaper.withAlphaComponent(0.16)
    )
    /// The hairline at a switcher card's edge in the dark: the paper's light tone, so a dark page
    /// or a site card on Deep Lagoon keeps its edge on the switcher's ground, as a light card does,
    /// without a heavier shadow. The system separator vanished there (cards-archive design review,
    /// 2026-12-01). Unused in the light, where the shadow lifts the card.
    public static let cardEdge = UIColor(
        regular: UIColor(light: UIColor(rgb: 0x0A2133, alpha: 0.12), dark: UIColor(rgb: 0xFFF6E6, alpha: 0.24)),
        private: coalPaper.withAlphaComponent(0.24)
    )

    // MARK: Site icons

    /// The small plate behind a site icon that is one dark shape on a clear ground (a black logo),
    /// only where it would vanish: on a dark ground (dark appearance, a private list). Light in
    /// both appearances, since it is only ever drawn on dark.
    public static let iconTileForDarkMark = UIColor(regular: UIColor(rgb: 0xDCE5EC), private: UIColor(rgb: 0xE4E4E4))
    /// The small plate behind a site icon that is one light shape on a clear ground (a white logo),
    /// only where it would vanish: on a light ground. Deep Lagoon in both appearances.
    public static let iconTileForLightMark = UIColor(light: UIColor(rgb: 0x16344A), dark: UIColor(rgb: 0x16344A))
    /// The hairline at a square site icon's own edge, so a white square keeps its edge on white.
    public static let iconTileEdge = UIColor(
        regular: UIColor(light: UIColor(rgb: 0x0A2133, alpha: 0.10), dark: UIColor(rgb: 0xFFF6E6, alpha: 0.12)),
        private: coalPaper.withAlphaComponent(0.12)
    )
    /// The faint plate under a site's letter while it has no icon: a quiet mark, not a box.
    public static let iconLetterFill = UIColor(
        regular: UIColor(light: UIColor(rgb: 0x0A2133, alpha: 0.07), dark: UIColor(rgb: 0xFFF6E6, alpha: 0.10)),
        private: coalPaper.withAlphaComponent(0.10)
    )

    // MARK: Text and symbols

    /// Body text and symbols. The system's label color, so contrast settings apply.
    public static let textPrimary = UIColor.label
    /// Supporting text: a suggestion's address, a placeholder.
    public static let textSecondary = UIColor.secondaryLabel
    /// The address pill's placeholder ("Search or enter address"). By day the system's secondary
    /// label. On the dark glass (the dark app, a private tab) a firmer step, Paper at 76% as
    /// `inkSecondary`: the system's 60% read faint there (start lane design review, 2026-11-30).
    /// Increase Contrast takes `inkSecondary`'s firmer step too.
    public static let placeholderInk = UIColor.anyThread { traits in
        traits.userInterfaceStyle == .dark
            ? darkInk(traits).withAlphaComponent(traits.accessibilityContrast == .high ? 0.9 : 0.76)
            : UIColor.secondaryLabel.resolvedColor(with: traits)
    }

    /// The light ink a dark surface thins for its supporting text and lines: Paper's cream, or Coal's
    /// neutral white inside what is private.
    private nonisolated static func darkInk(_ traits: UITraitCollection) -> UIColor {
        UIColor(rgb: traits[PrivateLook.self] ? 0xF4F4F4 : 0xFFF6E6)
    }

    // MARK: Paper sheets

    // Settings, History, Favorites, Archive and Downloads sit on the textured Paper ground
    // (`PaperBackground()`) with their rows grouped on flat cards a hair lifted from it. Each color
    // also has an Increase Contrast step: flatter, plainer cards and stronger lines.

    /// Ink on paper: the sheets' text. Deep Lagoon ink by day, Paper by night,
    /// a neutral white inside what is private.
    public static let ink = UIColor(
        regular: UIColor(light: UIColor(rgb: 0x0A2133), dark: UIColor(rgb: 0xFFF6E6)), private: coalPaper
    )

    /// Ink for a control that is there but can't act now (Back with nowhere to go, in the wide
    /// top bar): the system's disabled weight of it (`tertiaryLabel` is 30%), a step firmer under
    /// Increase Contrast.
    public static let inkDisabled = UIColor.anyThread { traits in
        let high = traits.accessibilityContrast == .high
        return traits.userInterfaceStyle == .dark
            ? darkInk(traits).withAlphaComponent(high ? 0.5 : 0.32)
            : UIColor(rgb: 0x0A2133, alpha: high ? 0.5 : 0.3)
    }

    /// Supporting text on paper: a row's address or value, a footer. Ink thinned to keep 4.5:1 on
    /// the ground and the cards.
    public static let inkSecondary = UIColor.anyThread { traits in
        let high = traits.accessibilityContrast == .high
        return traits.userInterfaceStyle == .dark
            ? darkInk(traits).withAlphaComponent(high ? 0.9 : 0.76)
            : UIColor(rgb: 0x0A2133, alpha: high ? 0.88 : 0.72)
    }

    /// A card of rows on the Paper ground: a hair lighter by day, a hair lifted by night. Flat
    /// and opaque, so a row costs no texture and no blending. By day a warm off-white (`#FFF9EE`,
    /// the cream's own warmth a step lighter), not the near-white `#FFFBF4`, which looked
    /// overexposed on the cream (owner feedback, 2026-11-28). Ink 15.7:1, secondary ink 6.5:1,
    /// the accent 4.7:1 on it. Increase Contrast keeps white cards.
    public static let paperCard = UIColor.anyThread { traits in
        let high = traits.accessibilityContrast == .high
        if traits[PrivateLook.self] { return UIColor(rgb: high ? 0x3A3A3A : 0x2C2C2C) }
        return traits.userInterfaceStyle == .dark
            ? UIColor(rgb: high ? 0x1A3850 : 0x11293D)
            : UIColor(rgb: high ? 0xFFFFFF : 0xFFF9EE)
    }

    /// The hairline between rows on a card, in the ink's own tone.
    public static let paperHairline = UIColor.anyThread { traits in
        let high = traits.accessibilityContrast == .high
        return traits.userInterfaceStyle == .dark
            ? darkInk(traits).withAlphaComponent(high ? 0.42 : 0.14)
            : UIColor(rgb: 0x0A2133, alpha: high ? 0.38 : 0.12)
    }

    /// The search sheet's card: paper over a blur of the page, so it reads as Plain's paper with
    /// the page's colors faintly through it (Arc Search's frosted sheet, in paper). Opaque paper
    /// under Increase Contrast.
    public static let sheetTint = UIColor { traits in
        let high = traits.accessibilityContrast == .high
        return traits.userInterfaceStyle == .dark
            ? UIColor(rgb: 0x11293D, alpha: high ? 1 : 0.78)
            : UIColor(rgb: 0xFFFBF4, alpha: high ? 1 : 0.8)
    }

    /// The search sheet's handle: quiet ink, about 3:1 on the card (it is the one visible way out).
    public static let sheetGrabber = UIColor { traits in
        let high = traits.accessibilityContrast == .high
        return traits.userInterfaceStyle == .dark
            ? darkInk(traits).withAlphaComponent(high ? 0.75 : 0.5)
            : UIColor(rgb: 0x0A2133, alpha: high ? 0.65 : 0.42)
    }

    /// Over the page while the search sheet is open: the page stays sharp and readable, a step
    /// dimmer, so the sheet is in front and the page is clearly a place to tap back to.
    public static let sheetScrim = UIColor(
        regular: UIColor(light: UIColor(rgb: 0x0A2133, alpha: 0.22), dark: UIColor(rgb: 0x000000, alpha: 0.36)),
        private: UIColor(rgb: 0x000000, alpha: 0.4)
    )

    /// Lagoon Blue for actions and checkmarks on paper: a step deeper by day (`#2366F0`, 4.7:1 on
    /// the card, where Lagoon itself gives 4.1:1) and the lighter glass step by night.
    public static let accentOnPaper = UIColor.anyThread { traits in
        if traits[PrivateLook.self] { return UIColor(rgb: 0xECECEC) }
        let high = traits.accessibilityContrast == .high
        return traits.userInterfaceStyle == .dark
            ? UIColor(rgb: high ? 0xB3CEFF : 0x8DB6FF)
            : UIColor(rgb: high ? 0x1A52D0 : 0x2366F0)
    }
    /// Words and digits on a fill of `accentOnPaper`: white by day, the paper's own dark by night
    /// and black on Coal's ink, where white is 2:1 or less.
    public static let onAccentOnPaper = UIColor(regular: UIColor(light: .white, dark: background), private: coalDeep)

    // MARK: Gradients

    /// The URL field's rim while it is focused, start to end.
    public static let focusRim: [UIColor] = [mint, lagoon]
    /// The URL field's rim in a private tab: Coal's ink into a mid grey, never the
    /// regular rim's blue.
    public static let privateFocusRim: [UIColor] = [coalInk, UIColor(rgb: 0x8C8C8C)]
    /// The load-progress bar, start to end. It ends in a coral tip.
    public static let progress: [UIColor] = [mint, lagoon, coral]
    /// The load-progress bar in a private tab: mid grey into Coal's ink, with a white tip. No
    /// blue inside private.
    public static let privateProgress: [UIColor] = [UIColor(rgb: 0x8C8C8C), coalInk, privateGlyph]
    /// Pull to refresh's color loop: dawn teal, Lagoon, the icon's violet bloom, Curl Coral, the
    /// order the icon's dawn runs (the shell keeps each in a lightness band that reads on its
    /// ground).
    public static let pullCycle: [UIColor] = [mint, lagoon, BrandArt.bloomViolet, coral]
    /// The same loop in a private tab: Coal's ink and two deeper greys, as the
    /// private chrome.
    public static let privatePullCycle: [UIColor] = [coalInk, UIColor(rgb: 0xA6A6A6), UIColor(rgb: 0x6A6A6A)]
    /// An armed pull's fill in a private tab, where a regular tab's is Lagoon: a grey two
    /// steps over the disc's lifted Coal, so the change shows, with the white arrow on it (7:1).
    public static let privatePullFill = UIColor(rgb: 0x565656)
    /// The pull's one color under Reduce Motion in a private tab: Coal's ink, on the disc
    /// of lifted Coal.
    public static let privatePullRest = coalInk
}

extension UIColor {
    /// A dynamic color whose provider may run on any thread. SwiftUI resolves colors on its render
    /// thread during some animations, where a provider isolated to the main actor (the module's
    /// default) traps; these providers only pick between fixed colors, so they need no actor.
    nonisolated static func anyThread(_ provider: @escaping @Sendable (UITraitCollection) -> UIColor) -> UIColor {
        UIColor(dynamicProvider: provider)
    }

    nonisolated convenience init(rgb: UInt32, alpha: CGFloat = 1) {
        self.init(
            red: CGFloat((rgb >> 16) & 0xFF) / 255,
            green: CGFloat((rgb >> 8) & 0xFF) / 255,
            blue: CGFloat(rgb & 0xFF) / 255,
            alpha: alpha
        )
    }

    /// One color on Paper and another inside what is private (`PrivateLook`).
    nonisolated convenience init(regular: UIColor, private: UIColor) {
        self.init(dynamicProvider: { @Sendable traits in
            traits[PrivateLook.self] ? `private` : regular.resolvedColor(with: traits)
        })
    }

    nonisolated convenience init(light: UIColor, dark: UIColor) {
        self.init(dynamicProvider: { @Sendable traits in traits.userInterfaceStyle == .dark ? dark : light })
    }
}
#endif
