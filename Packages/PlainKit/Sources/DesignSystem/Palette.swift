#if canImport(UIKit)
import UIKit

/// The "Paper & Lagoon" colors (Brand/identity.md) and the semantic colors features use. Features
/// never hard-code a color. Defined in code, not an asset catalog, so reading one at launch costs
/// no bundle lookup.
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

    /// The app mark's colors (Brand/identity.md), for the start screen and a new tab's card.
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

    /// The start screen's background warming toward Lagoon at the bottom, behind the mark.
    public static let startGlow = UIColor(
        light: UIColor(rgb: 0x33DBC7, alpha: 0.16), dark: UIColor(rgb: 0x3A2FCF, alpha: 0.28)
    )
    /// What dims the page behind the tab gallery's blur.
    public static let galleryDim = UIColor(rgb: 0x0A2133, alpha: 0.42)

    // MARK: Surfaces

    /// The window background. The launch screen color (`LaunchBackground` in Plain/Assets.xcassets)
    /// must match it, so the first frame comes without a flash.
    public static let background = UIColor(light: UIColor(rgb: 0xFFF6E6), dark: UIColor(rgb: 0x0A2133))

    /// Something that sits on the background: a favorite's tile, a pressed row.
    public static let surface = UIColor(regular: UIColor(light: .white, dark: UIColor(rgb: 0x16344A)), private: coalLifted)

    /// The tint mixed into Liquid Glass on floating controls. Light enough that the glass still
    /// refracts the page; more reads as a paper fill. `ChromeScrim` keeps the host legible.
    public static let glassTint = UIColor(
        light: UIColor(rgb: 0xFFF6E6, alpha: 0.55), dark: UIColor(rgb: 0x16344A, alpha: 0.6)
    )

    /// The tint of a glass card of sentences by the bar: firmer than `glassTint`, which leaves a
    /// sentence near 4:1 over a white page by night. Words on it keep 4.5:1 over any page
    /// (`InkContrastTests`).
    public static let cardGlassTint = UIColor(
        light: UIColor(rgb: 0xFFF6E6, alpha: 0.88), dark: UIColor(rgb: 0x16344A, alpha: 0.84)
    )

    /// The tint of the glass band across the top of a wide screen: a little lighter than
    /// `glassTint`, so the capsules on it read as their own layer.
    public static let bandGlassTint = UIColor(
        light: UIColor(rgb: 0xFFF6E6, alpha: 0.3), dark: UIColor(rgb: 0x16344A, alpha: 0.42)
    )

    /// For glass that floats over the Paper background itself, where the full `glassTint` doubles
    /// the Paper and reads as gold.
    public static let glassTintOnPaper = UIColor(
        light: UIColor(rgb: 0xFFFFFF, alpha: 0.35), dark: UIColor(rgb: 0x16344A, alpha: 0.45)
    )

    /// The search field's glass as it looks on the sheet: stands in for it while the glass changes
    /// mode (`AddressPill.coverWithMode`).
    public static let fieldOnSheet = UIColor(light: UIColor(rgb: 0xFCF4E2), dark: UIColor(rgb: 0x092031))

    // MARK: Private browsing: Coal

    // Private reads at a glance by more than colour: Coal chrome, the private mark and the word
    // "Private" leading the address, and the filled side of the Private | Tabs switch. Neutral in
    // every step. On black a deeper step cannot be seen, so what stands on Coal is lifted
    // (docs/decisions.md, "Private in black paper").

    /// Coal: black paper, the ground of everything private.
    public static let coal = UIColor(rgb: 0x121212)
    /// Coal a step lifted: a card or the tab on screen, on Coal.
    public static let coalLifted = UIColor(rgb: 0x2C2C2C)
    /// Half that step: the address capsule and the floating buttons on Coal.
    public static let coalRaised = UIColor(rgb: 0x212121)
    /// The deepest black: words on Coal's ink, and the foot of the private mark's window.
    public static let coalDeep = UIColor(rgb: 0x0C0C0C)
    /// The ink on Coal, neutral: 8:1 or more on the private glass over any page.
    public static let coalInk = UIColor(rgb: 0xECECEC)
    /// Text and hairlines on Coal, thinned as Paper's cream is by night: that cream turns brown on black.
    public static let coalPaper = UIColor(rgb: 0xF4F4F4)
    /// The underside of a folded sheet of Coal, crease to free edge.
    public static let coalUnderside: [UIColor] = [UIColor(rgb: 0x565656), UIColor(rgb: 0x303030)]

    /// A live glyph on the private (Coal) glass. Pure white, fixed: the glass picks its content's
    /// style from the page behind it, so a glyph left to it draws dark or dimmed, and any other
    /// light comes out a fifth dimmer under Increase Contrast. 10:1 or more over any page.
    public static let privateGlyph = UIColor.white

    /// A bar glyph that cannot act right now, on the private glass: dimmer, and still readable (6:1
    /// on Coal), so a dimmed Back alone in its capsule never looks like empty glass.
    public static let privateGlyphDimmed = privateGlyph.withAlphaComponent(0.55)

    /// The glass tint of the chrome while a private tab is on screen, in both appearances. Dark
    /// glass hardly shows a lighter tint, so its step is made by `privateGlassLift`. Text on it is
    /// 10:1 or more over a white page.
    public static let privateGlassTint = coalRaised.withAlphaComponent(0.96)

    /// The same on the switcher's paper, where the glass draws darker: the bar's tint would come
    /// out at the ground's own light.
    public static let privateGlassTintOnPaper = UIColor(rgb: 0x3A3A3A, alpha: 0.96)

    /// Lifts that glass to the raised step on screen: without it the capsule sinks into the paper
    /// and into a black page.
    public static let privateGlassLift = UIColor.white.withAlphaComponent(0.065)

    /// The line at that glass's edge (`Glass.setPrivateEdge`), so it stands out on a black page.
    public static let privateGlassEdge = coalPaper.withAlphaComponent(0.24)

    /// The top band's private tint: Coal itself, so the band and the sidebar beside it are one
    /// sheet.
    /// Solid: a white page washes out a translucent one.
    public static let privateBandGlassTint = coal
    /// Brings the band up to Coal on screen: its glass draws Coal's tint as pure black.
    public static let privateBandLift = UIColor.white.withAlphaComponent(0.07)

    /// The Duo outer screen's side bar in a private tab (`VerticalBarGround`) where it is flat.
    public static let privateBarGround = coal

    public static let privateAccent = coalInk

    /// The selected Private side of the Private | Tabs switch (`privateSelectionInk` on it: 12:1).
    public static let privateSelection = coalInk
    /// A private tab's title in the strip while it is not on screen (10:1 on Coal).
    public static let privateInactiveTitle = privateGlyph.withAlphaComponent(0.8)
    /// The text on `privateSelection`.
    public static let privateSelectionInk = coalDeep

    /// The tab switcher's selected Tabs segment (on the always-dark gallery) and the text on it.
    public static let galleryModeLight = UIColor(rgb: 0xF4F1EA)
    public static let galleryModeInk = UIColor(rgb: 0x0A2133)

    /// The background of what is private and drawn dark. In a light app the strip behind the status
    /// bar takes the light step.
    public static let privateBackground = UIColor(light: UIColor(rgb: 0xE8E8E8), dark: coal)

    /// The search sheet's card in a private tab: Coal over the blur (opaque under Increase
    /// Contrast).
    public static let privateSheetTint = UIColor.anyThread { traits in
        UIColor(rgb: 0x121212, alpha: traits.accessibilityContrast == .high ? 1 : 0.96)
    }

    /// The private start screen's glow: Coal's ink, low at the bottom.
    public static let privateGlow = coalInk.withAlphaComponent(0.05)

    /// Lagoon Blue for text and symbols on glass: a lighter step in dark mode, to keep its
    /// contrast.
    public static let accentOnGlass = UIColor(regular: UIColor(light: lagoon, dark: UIColor(rgb: 0x8DB6FF)), private: coalInk)

    /// Lagoon Blue for an action's words on a glass card: 4.5:1 or more whatever page is behind it,
    /// where Lagoon is 3.9:1 on paper glass.
    public static let accentTextOnGlass = UIColor(light: UIColor(rgb: 0x1A52D0), dark: UIColor(rgb: 0xB3CEFF))

    /// A filled button's ground under white words: 5.0:1 in both modes, where Lagoon itself gives
    /// 4.2:1.
    public static let accentFill = UIColor(rgb: 0x2366F0)

    /// The soft shadow under tab cards, so they lift off the Paper background.
    public static let floatingShadow = UIColor(light: UIColor(rgb: 0x0A2133), dark: .black)

    /// A row or button under the finger.
    public static let pressed = UIColor(
        regular: UIColor(light: UIColor(rgb: 0x2973FF, alpha: 0.10), dark: UIColor(rgb: 0x2973FF, alpha: 0.22)),
        private: coalInk.withAlphaComponent(0.16)
    )

    /// What dims the page and the bar under the sidebar's drawer (portrait).
    public static let drawerScrim = UIColor(
        regular: UIColor(light: UIColor(rgb: 0x0A2133, alpha: 0.22), dark: UIColor(rgb: 0x000000, alpha: 0.4)),
        private: UIColor(rgb: 0x000000, alpha: 0.44)
    )

    // MARK: Tab plates

    /// The plate under a tab that is not on screen, so each reads as its own thing over any page.
    /// Half the card's weight: the tab on screen stays the one solid card.
    public static let tabPlate = UIColor(light: UIColor(rgb: 0xFFFFFF, alpha: 0.5), dark: UIColor(rgb: 0x16344A, alpha: 0.55))
    /// A private tab's plate: Coal lifted, as its glass (the private list is drawn dark).
    public static let privateTabPlate = UIColor(light: UIColor(rgb: 0xE8E8E8, alpha: 0.85), dark: coalLifted.withAlphaComponent(0.55))
    /// The hairline around a tab's plate: it keeps the plate's edge over a white page or a dark one.
    public static let tabPlateEdge = UIColor(
        regular: UIColor(light: UIColor(rgb: 0x0A2133, alpha: 0.12), dark: UIColor(rgb: 0xFFF6E6, alpha: 0.14)),
        private: coalPaper.withAlphaComponent(0.16)
    )
    /// The hairline at a switcher card's edge in the dark, where the system separator vanishes on
    /// Deep Lagoon. Unused in the light, where the shadow lifts the card.
    public static let cardEdge = UIColor(
        regular: UIColor(light: UIColor(rgb: 0x0A2133, alpha: 0.12), dark: UIColor(rgb: 0xFFF6E6, alpha: 0.24)),
        private: coalPaper.withAlphaComponent(0.24)
    )

    // MARK: Site icons

    /// The plate behind a site icon that is one dark shape on a clear ground, only on a dark
    /// ground, so it is light in both appearances.
    public static let iconTileForDarkMark = UIColor(regular: UIColor(rgb: 0xDCE5EC), private: UIColor(rgb: 0xE4E4E4))
    /// The plate behind a site icon that is one light shape on a clear ground, only on a light
    /// ground.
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
    /// The address pill's placeholder. On the dark glass Paper at 76%, as `inkSecondary`: the
    /// system's 60% reads faint there.
    public static let placeholderInk = UIColor.anyThread { traits in
        traits.userInterfaceStyle == .dark
            ? darkInk(traits).withAlphaComponent(traits.accessibilityContrast == .high ? 0.9 : 0.76)
            : UIColor.secondaryLabel.resolvedColor(with: traits)
    }

    /// The light ink a dark surface thins for its supporting text and lines.
    private nonisolated static func darkInk(_ traits: UITraitCollection) -> UIColor {
        UIColor(rgb: traits[PrivateLook.self] ? 0xF4F4F4 : 0xFFF6E6)
    }

    // MARK: Paper sheets

    // Settings, History, Favorites, Archive and Downloads sit on the textured Paper ground with
    // their rows on flat cards. Each color also has an Increase Contrast step.

    /// Ink on paper: the sheets' text.
    public static let ink = UIColor(
        regular: UIColor(light: UIColor(rgb: 0x0A2133), dark: UIColor(rgb: 0xFFF6E6)), private: coalPaper
    )

    /// Ink for a control that is there but can't act now: the system's disabled weight, firmer
    /// under
    /// Increase Contrast.
    public static let inkDisabled = UIColor.anyThread { traits in
        let high = traits.accessibilityContrast == .high
        return traits.userInterfaceStyle == .dark
            ? darkInk(traits).withAlphaComponent(high ? 0.5 : 0.32)
            : UIColor(rgb: 0x0A2133, alpha: high ? 0.5 : 0.3)
    }

    /// Supporting text on paper: 4.5:1 on the ground and the cards.
    public static let inkSecondary = UIColor.anyThread { traits in
        let high = traits.accessibilityContrast == .high
        return traits.userInterfaceStyle == .dark
            ? darkInk(traits).withAlphaComponent(high ? 0.9 : 0.76)
            : UIColor(rgb: 0x0A2133, alpha: high ? 0.88 : 0.72)
    }

    /// A card of rows on the Paper ground. Flat and opaque, so a row costs no texture and no
    /// blending. By day a warm off-white: a near-white looks overexposed on the cream.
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

    /// The search sheet's card: paper over a blur of the page. Opaque under Increase Contrast.
    public static let sheetTint = UIColor { traits in
        let high = traits.accessibilityContrast == .high
        return traits.userInterfaceStyle == .dark
            ? UIColor(rgb: 0x11293D, alpha: high ? 1 : 0.78)
            : UIColor(rgb: 0xFFFBF4, alpha: high ? 1 : 0.8)
    }

    /// The search sheet's handle: about 3:1 on the card (it is the one visible way out).
    public static let sheetGrabber = UIColor { traits in
        let high = traits.accessibilityContrast == .high
        return traits.userInterfaceStyle == .dark
            ? darkInk(traits).withAlphaComponent(high ? 0.75 : 0.5)
            : UIColor(rgb: 0x0A2133, alpha: high ? 0.65 : 0.42)
    }

    /// Over the page while the search sheet is open: a step dimmer, and still readable.
    public static let sheetScrim = UIColor(
        regular: UIColor(light: UIColor(rgb: 0x0A2133, alpha: 0.22), dark: UIColor(rgb: 0x000000, alpha: 0.36)),
        private: UIColor(rgb: 0x000000, alpha: 0.4)
    )

    /// Lagoon Blue for actions and checkmarks on paper: 4.7:1 on the card by day, where Lagoon
    /// itself gives 4.1:1.
    public static let accentOnPaper = UIColor.anyThread { traits in
        if traits[PrivateLook.self] { return UIColor(rgb: 0xECECEC) }
        let high = traits.accessibilityContrast == .high
        return traits.userInterfaceStyle == .dark
            ? UIColor(rgb: high ? 0xB3CEFF : 0x8DB6FF)
            : UIColor(rgb: high ? 0x1A52D0 : 0x2366F0)
    }
    /// Words and digits on a fill of `accentOnPaper`: by night white on it is 2:1 or less.
    public static let onAccentOnPaper = UIColor(regular: UIColor(light: .white, dark: background), private: coalDeep)

    // MARK: Gradients

    public static let focusRim: [UIColor] = [mint, lagoon]
    /// The URL field's rim in a private tab.
    public static let privateFocusRim: [UIColor] = [coalInk, UIColor(rgb: 0x8C8C8C)]
    /// The load-progress bar, start to end. It ends in a coral tip.
    public static let progress: [UIColor] = [mint, lagoon, coral]
    /// The load-progress bar in a private tab, start to end.
    public static let privateProgress: [UIColor] = [UIColor(rgb: 0x8C8C8C), coalInk, privateGlyph]
    /// Pull to refresh's color loop. The shell keeps each in a lightness band that reads on its
    /// ground.
    public static let pullCycle: [UIColor] = [mint, lagoon, BrandArt.bloomViolet, coral]
    public static let privatePullCycle: [UIColor] = [coalInk, UIColor(rgb: 0xA6A6A6), UIColor(rgb: 0x6A6A6A)]
    /// An armed pull's fill in a private tab, two steps over the disc's lifted Coal, so the change
    /// shows (white arrow on it 7:1).
    public static let privatePullFill = UIColor(rgb: 0x565656)
    /// The pull's one color under Reduce Motion in a private tab.
    public static let privatePullRest = coalInk
}

extension UIColor {
    /// A dynamic color whose provider may run on any thread. SwiftUI resolves colors on its render
    /// thread during some animations, where a provider isolated to the main actor (the module's
    /// default) traps.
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
