#if os(iOS) && DEBUG
import BrowserCore
import DesignSystem
import SwiftUI

/// A comment sent into a Messages chat (docs/research/site-comments.md, section 9): the host's
/// first letter on Plain's site tile and the host, the author, then the text, up to 3 lines. The
/// post card's paper, corner, hairline and insets (`PostCardView`), so the two cards read as one
/// family in a conversation. No favicon (nothing is fetched), no like count. A tap opens the host
/// with the Site Comments sheet over it, at this comment.
public struct SiteCommentCard: View {
    let host: String
    let handle: String
    let text: String

    public init(host: String, handle: String, text: String) {
        self.host = host
        self.handle = handle
        self.text = text
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            // What kind of card this is, as the post card names its platform; a host too long to
            // share the line keeps it alone (the tile and the layout already say what it is).
            ViewThatFits(in: .horizontal) {
                header(labeled: true)
                header(labeled: false)
            }
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text("@\(handle)")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Style.ink)
                Text(text)
                    .font(.subheadline)
                    .foregroundStyle(Style.ink)
                    .lineLimit(3)
            }
        }
        .padding(Spacing.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Style.card, in: RoundedRectangle(cornerRadius: Self.radius, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: Self.radius, style: .continuous).strokeBorder(Style.hairline, lineWidth: 0.5) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(localized: "Site Comments, \(host), @\(handle), \(text)"))
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("siteCommentCard")
    }

    private func header(labeled: Bool) -> some View {
        HStack(spacing: Spacing.xs + Spacing.xxs) {
            tile
            Text(host)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Style.ink)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: Spacing.s)
            if labeled {
                Text(SiteCommentsWording.title)
                    .font(.footnote)
                    .foregroundStyle(Style.inkSecondary)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
    }

    /// The post card's corner.
    static let radius: CGFloat = 18
    /// The tile: the tab lists' letter plate at the card's header size.
    static let tileSide: CGFloat = 20

    /// The host's first letter in New York on the faint plate the tab lists give a site without
    /// an icon (`SiteIconView`).
    private var tile: some View {
        Text(host.first.map { String($0).uppercased() } ?? "")
            .font(.system(size: (Self.tileSide * 0.74).rounded(), weight: .semibold, design: .serif))
            .foregroundStyle(Style.inkSecondary)
            .frame(width: Self.tileSide, height: Self.tileSide)
            .background(
                Color(uiColor: Palette.iconLetterFill),
                in: RoundedRectangle(cornerRadius: (Self.tileSide * CGFloat(FixedChoices.siteIconCornerShare)).rounded(), style: .continuous)
            )
            .accessibilityHidden(true)
    }
}
#endif
