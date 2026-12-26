#if canImport(SwiftUI)
import SwiftUI
#endif
#if canImport(UIKit)
import UIKit
#endif

/// Plain's glyphs: one symbol for each meaning, and one meaning for each symbol
/// (docs/ui-motion.md, "Glyphs"). A case's raw value is its symbol's name: an SF Symbol, or one of
/// Plain's own when it starts with `plain.` (Symbols.xcassets). Swift refuses two
/// cases with the same raw value, so a symbol can never quietly mean two things. The same action
/// shows the same symbol in a menu, a swipe, a button and a row.
///
/// Outline for an action (a menu item, a button, a swipe); `.fill` for a state shown on content
/// (a row's mark, a header's mark). An action and the state it leaves are two cases (`mute` and
/// `muted`). Symbols that only one screen uses, and the shell's established ones, may stay as
/// literals; a symbol that a second screen needs comes here first.
public enum Glyph: String, CaseIterable, Sendable {
    // MARK: Plain's identity marks (the shell's; listed so nothing else takes them)

    /// Private browsing, an action toward it: Plain's P with its eye closed ("Plain isn't
    /// looking"). Taken: never Block, never a content blocker, never Hide.
    case privateBrowsing = "plain.private"
    /// The reader (Show Reader, the side pane's Reader, the pill's short Reader lead).
    case reader = "doc.plaintext"
    /// Post View, Plain's own view of a social post (the pill's short Post View lead).
    case postView = "play.rectangle.on.rectangle"
    /// A translated page (Translate Page, the pill's short Translated lead).
    case translate = "translate"
    /// Not secure: the connection (the pill's short Not Secure lead).
    case insecure = "exclamationmark.triangle"
    /// Private browsing as a state (the private glass, a private card).
    case privateMark = "plain.private.fill"
    /// Leaving private browsing: the eye opens again.
    case leavePrivate = "plain.private.leave"
    /// Content blocking (the page menu's toggle, the privacy report).
    case contentBlocking = "shield.lefthalf.filled"
    /// Open Blocked Pages: a site whose blocked pages the user chose to open.
    case openBlockedPages = "shield.slash"
    /// Pop-ups: a window a page opens over itself (the notice's Allow Pop-ups, Site Settings).
    case popups = "rectangle.on.rectangle.angled"

    /// Frameless: the page alone on screen. Its four corner brackets are the icon's flight too.
    case frameless = "viewfinder"

    // MARK: Actions on a message, a link or a page (menus, swipes, buttons)

    case reply = "arrowshape.turn.up.left"
    case copy = "doc.on.doc"
    case copyLink = "link"
    case share = "square.and.arrow.up"
    /// Save to Photos or Files (the media viewer's Save).
    case save = "square.and.arrow.down"
    /// Files: attach from or open in the Files app.
    case files = "folder"
    /// Open in a tab (History, Archive, Reading List, Favorites, a message's card).
    case open = "arrow.up.forward.app"
    case edit = "pencil"
    case delete = "trash"
    /// Take back a message that left (Messages' Undo Send).
    case unsend = "arrow.uturn.backward.circle"
    /// Try again, reload a part of a screen.
    case retry = "arrow.clockwise"
    case report = "flag"
    /// Block a person. `nosign`, not `hand.raised`: that was private browsing until 2026-12-22.
    case block = "nosign"
    case unblock = "person.crop.circle.badge.checkmark"
    /// Turn a conversation's notifications off for a while (an action).
    case mute = "bell.slash"
    /// Notifications on: Unmute, the Notifications row.
    case notifications = "bell"
    case pin = "pin"
    case unpin = "pin.slash"
    case markUnread = "message.badge"
    case markRead = "message"
    /// Send a page or a comment into Messages, from outside a conversation.
    case sendInPlain = "paperplane"

    // MARK: Controls

    /// Send in a composer (Messages and Site Comments), drawn on an ink plate (`GlyphSize.plate`).
    case send = "arrow.up"
    /// Go on from a field (Find a handle, the email's next step): accent, hierarchical.
    case submit = "arrow.forward.circle.fill"
    case back = "chevron.backward"
    /// A row that opens another screen.
    case disclosure = "chevron.forward"
    /// A section that opens in place (rotated a half turn when open, never swapped).
    case expand = "chevron.down"
    /// Close a sheet or a card (a tab card's ×).
    case close = "xmark"
    /// End something that rides above a field (a reply, a link's card, a line): secondary.
    case dismiss = "xmark.circle.fill"
    case newMessage = "square.and.pencil"
    /// A row's or a page's menu of more actions.
    case more = "ellipsis"
    /// The user's own code, to show to a friend.
    case myCode = "qrcode"
    /// Scan a friend's code with the camera.
    case scanCode = "qrcode.viewfinder"
    case search = "magnifyingglass"
    /// Yes: picked in a list of choices, a field that is right (a handle that is free), a step
    /// done (a report sent). Accent. Its empty state is `unchecked`.
    case checked = "checkmark.circle.fill"
    case unchecked = "circle"

    // MARK: States shown on content (filled)

    /// A message that did not leave: Coral.
    case notSent = "exclamationmark.circle.fill"
    /// A message waiting to send (offline, or held until the other person accepts a request).
    /// Clock means only this.
    case waiting = "clock"
    case muted = "bell.slash.fill"
    case pinned = "pin.fill"
    /// A person's safety key changed, waiting for Accept.
    case keyChanged = "person.badge.key.fill"
    case offline = "wifi.slash"
    /// A verified person, beside their name: accent. Means only this.
    case verified = "checkmark.seal.fill"
    /// A group with an unread mention of the user or reply to them (the list row's mark;
    /// group mentions).
    case mention = "at"
    /// The same, as a pinned avatar's corner mark: filled, a state on content.
    case mentioned = "at.circle.fill"

    // MARK: Places and people

    case messages = "bubble.left.and.bubble.right"
    /// Messages on screen: the pill's glyph while the pane or the surface shows it.
    case messagesShown = "bubble.left.and.bubble.right.fill"
    case siteComments = "text.bubble"
    case passport = "person.crop.circle"
    case addFriend = "person.badge.plus"
    /// Friend requests waiting for an answer.
    case requests = "person.crop.circle.badge.questionmark"
    /// A group: its avatar with no picture (filled) and New Group.
    case group = "person.2.fill"
    case nearby = "person.wave.2"
    /// Looking for people nearby (animated only while looking).
    case looking = "dot.radiowaves.left.and.right"
    case photo = "photo"
    /// A grid of photos folding back into its stack.
    case stack = "rectangle.stack"
    case camera = "camera"
    case play = "play.fill"

    // MARK: Listen to Page

    /// Listen to Page: the page sheet's row (the action) and the pill's glyph while the voice is
    /// paused (in the ink). Not `speaker.wave.2`: that is the intro's music. Headphones read as
    /// "listen" with or without them.
    case listen = "headphones"
    /// The pill's Listen glyph while the voice speaks: the same headphones on a filled disc in the
    /// accent, so playing and paused differ in shape as well as color (dark mode, color blindness).
    case listenPlaying = "headphones.circle.fill"

    // MARK: AutoFill

    /// A saved address (contact details for forms): the suggestion over the keyboard and
    /// Settings > AutoFill. Not `passport`: that is the user's Plain profile.
    case address = "person.text.rectangle"
    /// A saved payment card.
    case card = "creditcard"
    /// Read a card with the camera.
    case scanCard = "creditcard.viewfinder"

    // MARK: Notices (moderation notices and appeals)

    /// The Passport's Notices row: a letter from Plain, opened. Not `bell` (notifications) and
    /// not a warning sign: most entries are answers, reversals or a report's outcome.
    case notices = "envelope.open"
    /// A decision reversed: the comment or the account is back.
    case reversed = "checkmark.circle"

    /// The names of Plain's own symbols start with this (Brand/tools/gen_private_symbol.swift).
    nonisolated static let ownPrefix = "plain."
}

/// How big a glyph is drawn, by where it sits (docs/ui-motion.md, "Sizes and weights"). A glyph
/// beside text follows that text's style, so it grows with Dynamic Type and takes the text's
/// weight; fixed sizes are only for fixed chrome and plates.
public enum GlyphSize: Sendable {
    /// A sheet header's control (New Message, Back): body, large, semibold.
    case header
    /// A row's leading symbol (Passport, Settings-like rows): body, accent, regular.
    case row
    /// A row's status mark in its meta line (muted, waiting, not sent): footnote, small.
    case status
    /// Inside a line of text of `style`.
    case inline(GlyphTextStyle)
    /// A row's disclosure chevron: footnote, semibold, tertiary ink.
    case disclosure
    /// An empty screen's symbol over its sentence: title1, regular.
    case empty
    /// Centered on a round plate of this diameter (Send, Play, a card's ×): 45% of it,
    /// semibold.
    case plate(diameter: Double)

    /// The plate's glyph as a share of its diameter: between the tab card's × (10 pt on 24) and
    /// the composer's Send (15 on 30), which read as one family at 45%.
    public static let plateShare = 0.45
}

/// The text styles a glyph may sit in, platform-free so the token set builds anywhere.
public enum GlyphTextStyle: Sendable {
    case body, subheadline, footnote, caption1, caption2, headline
}

#if canImport(UIKit)
extension GlyphTextStyle {
    var uiTextStyle: UIFont.TextStyle {
        switch self {
        case .body: .body
        case .subheadline: .subheadline
        case .footnote: .footnote
        case .caption1: .caption1
        case .caption2: .caption2
        case .headline: .headline
        }
    }
}

extension GlyphSize {
    /// The UIKit symbol configuration for this place.
    public var configuration: UIImage.SymbolConfiguration {
        switch self {
        case .header:
            UIImage.SymbolConfiguration(textStyle: .body, scale: .large)
                .applying(UIImage.SymbolConfiguration(weight: .semibold))
        case .row:
            UIImage.SymbolConfiguration(textStyle: .body)
        case .status:
            UIImage.SymbolConfiguration(textStyle: .footnote, scale: .small)
        case .inline(let style):
            UIImage.SymbolConfiguration(textStyle: style.uiTextStyle, scale: .small)
        case .disclosure:
            UIImage.SymbolConfiguration(textStyle: .footnote)
                .applying(UIImage.SymbolConfiguration(weight: .semibold))
        case .empty:
            UIImage.SymbolConfiguration(textStyle: .title1)
        case .plate(let diameter):
            UIImage.SymbolConfiguration(pointSize: (diameter * Self.plateShare).rounded(), weight: .semibold)
        }
    }
}

extension UIImage {
    /// The glyph's symbol, sized for its place.
    public convenience init?(glyph: Glyph, size: GlyphSize? = nil) {
        self.init(symbol: glyph.rawValue, withConfiguration: size?.configuration)
    }

    /// A symbol by its name, for the places that keep names (a menu item, a row, a help place):
    /// one of Plain's own (`plain.private`), else the system's.
    public convenience init?(symbol name: String, withConfiguration configuration: UIImage.Configuration? = nil) {
        if name.hasPrefix(Glyph.ownPrefix) {
            self.init(named: name, in: .module, with: configuration)
        } else {
            self.init(systemName: name, withConfiguration: configuration)
        }
    }
}
#endif

#if canImport(SwiftUI)
extension Image {
    /// The glyph's symbol. Size it with the text it sits in (`.font`), as SwiftUI does.
    public init(glyph: Glyph) {
        self.init(symbol: glyph.rawValue)
    }

    /// A symbol by its name, as `UIImage(symbol:)`.
    public init(symbol name: String) {
        if name.hasPrefix(Glyph.ownPrefix) {
            self.init(name, bundle: .module)
        } else {
            self.init(systemName: name)
        }
    }
}

extension Label where Title == Text, Icon == Image {
    /// A label with the glyph for its action, for menus and buttons. `title` is shown as given:
    /// pass the words already localized (`String(localized:)`); a literal here stays English.
    public init(_ title: String, glyph: Glyph) {
        self.init { Text(title) } icon: { Image(glyph: glyph) }
    }
}
#endif
