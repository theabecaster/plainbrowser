import Foundation
import Testing
@testable import WebEngine

/// The link menu's items and the PDF check: pure rules, so they also run on macOS.
@Suite struct LinkMenuRulesTests {
    let web = URL(string: "https://example.com/page")!
    let image = URL(string: "https://example.com/a.png")!

    /// The whole menu fits under the preview: iPhone 17, the Duo's outer screen, an iPhone SE, and
    /// the largest text; beside it in compact height.
    @Test func previewLeavesRoomForTheWholeMenu() {
        let screens: [(CGSize, CGFloat, CGFloat)] = [
            (CGSize(width: 402, height: 874), 62, 34), (CGSize(width: 466, height: 678), 20, 20),
            (CGSize(width: 375, height: 667), 20, 0),
        ]
        for (window, top, bottom) in screens {
            // A link (5 items, 3 sections) and a linked image (7 items, 4 sections), default to
            // the largest text.
            for (rows, sections) in [(5, 3), (7, 4)] {
                for rowHeight in [LinkMenuRules.menuRowHeight, 64, 110] {
                    let menu = CGFloat(rows) * rowHeight + CGFloat(sections - 1) * LinkMenuRules.previewSectionGap
                    guard let size = LinkMenuRules.previewSize(
                        window: window, safeTop: top, safeBottom: bottom, rows: rows, sections: sections,
                        rowHeight: rowHeight, menuBeside: false
                    ) else {
                        // No preview only when a useful one could not fit.
                        #expect(window.height - bottom - top - 16 * 3 - menu - 32 < LinkMenuRules.previewMinimumHeight)
                        continue
                    }
                    #expect(top + 16 + size.height + 16 + menu <= window.height - bottom, "\(window) at \(rowHeight) pt rows")
                    #expect(size.width <= window.width - 32)
                    #expect(size.height >= LinkMenuRules.previewMinimumHeight)
                }
            }
        }
        // The usual case always has a preview.
        #expect(LinkMenuRules.previewSize(
            window: CGSize(width: 402, height: 874), safeTop: 62, safeBottom: 34, rows: 5, sections: 3,
            rowHeight: LinkMenuRules.menuRowHeight, menuBeside: false
        ) != nil)
        let landscape = LinkMenuRules.previewSize(
            window: CGSize(width: 874, height: 402), safeTop: 0, safeBottom: 21, rows: 5, sections: 3,
            rowHeight: LinkMenuRules.menuRowHeight, menuBeside: true
        )
        #expect(landscape.map { $0.height <= 402 - 21 - 32 && $0.width <= 874 / 2 } == true)
    }

    @Test func webLinkSections() {
        let sections = LinkMenuRules.sections(
            for: LinkElement(linkURL: web, imageURL: nil), canOpenInOtherPane: false, canSaveImages: true
        )
        #expect(sections == [[.openInNewTab, .openInPrivateTab, .openInBackground], [.copyLink, .share], [.downloadLinkedFile]])
    }

    /// Open in Private Tab on regular pages only: in a private tab, Open in New Tab is private.
    @Test func openInPrivateTabOnRegularPagesOnly() {
        let element = LinkElement(linkURL: web, imageURL: nil)
        let regular = LinkMenuRules.sections(for: element, canOpenInOtherPane: false, canSaveImages: true)
        #expect(regular.first == [.openInNewTab, .openInPrivateTab, .openInBackground])
        let inPrivate = LinkMenuRules.sections(for: element, canOpenInOtherPane: false, canSaveImages: true, inPrivateTab: true)
        #expect(inPrivate.first == [.openInNewTab, .openInBackground])
        // Never for app links or an image alone.
        let mail = LinkElement(linkURL: URL(string: "mailto:a@example.com")!, imageURL: nil)
        #expect(!LinkMenuRules.sections(for: mail, canOpenInOtherPane: false, canSaveImages: true).joined().contains(.openInPrivateTab))
        let picture = LinkElement(linkURL: nil, imageURL: image)
        #expect(!LinkMenuRules.sections(for: picture, canOpenInOtherPane: false, canSaveImages: true).joined().contains(.openInPrivateTab))
    }

    @Test func otherPaneOnlyWhenTheShellHasOne() {
        let sections = LinkMenuRules.sections(
            for: LinkElement(linkURL: web, imageURL: nil), canOpenInOtherPane: true, canSaveImages: true
        )
        #expect(sections.first == [.openInNewTab, .openInPrivateTab, .openInBackground, .openInOtherPane])
        let windowed = LinkMenuRules.sections(
            for: LinkElement(linkURL: web, imageURL: nil), canOpenInOtherPane: true, canOpenInNewWindow: true,
            canSaveImages: true
        )
        #expect(windowed.first == [.openInNewTab, .openInPrivateTab, .openInBackground, .openInOtherPane, .openInNewWindow])
    }

    @Test func linkedImageAddsImageSectionLast() {
        let sections = LinkMenuRules.sections(
            for: LinkElement(linkURL: web, imageURL: image), canOpenInOtherPane: false, canSaveImages: true
        )
        #expect(sections.last == [.saveImage, .copyImage])
        let noPhotos = LinkMenuRules.sections(
            for: LinkElement(linkURL: nil, imageURL: image), canOpenInOtherPane: false, canSaveImages: false
        )
        #expect(noPhotos == [[.copyImage]])
    }

    @Test func appLinksCanOnlyBeCopiedOrShared() {
        let mail = URL(string: "mailto:a@example.com")!
        let element = LinkElement(linkURL: mail, imageURL: nil)
        #expect(LinkMenuRules.sections(for: element, canOpenInOtherPane: true, canSaveImages: true) == [[.copyLink, .share]])
        #expect(!LinkMenuRules.hasPreview(element))
        #expect(LinkMenuRules.hasPreview(LinkElement(linkURL: web, imageURL: nil)))
        #expect(LinkMenuRules.sections(for: LinkElement(linkURL: nil, imageURL: nil), canOpenInOtherPane: true, canSaveImages: true).isEmpty)
    }

    @Test func onlyFetchableImageAddresses() {
        #expect(LinkMenuRules.fetchableImageURL("https://example.com/a.png") != nil)
        #expect(LinkMenuRules.fetchableImageURL("data:image/png;base64,AAAA") != nil)
        #expect(LinkMenuRules.fetchableImageURL("blob:https://example.com/123") == nil)
        #expect(LinkMenuRules.fetchableImageURL(nil) == nil)
    }

    @Test func pdfTypes() {
        #expect(NavigationRules.isPDF(mimeType: "application/pdf"))
        #expect(NavigationRules.isPDF(mimeType: "Application/PDF"))
        #expect(!NavigationRules.isPDF(mimeType: "text/html"))
        #expect(!NavigationRules.isPDF(mimeType: nil))
    }

    /// docs/ui-reference.md: menu items are Title Case (minor words such as "in" stay lower case
    /// after the first). The rule, not the strings, so a rewording doesn't fail it.
    @Test func menuWordingIsTitleCase() {
        let minor: Set<Substring> = ["a", "an", "and", "as", "at", "by", "for", "in", "of", "on", "or", "the", "to"]
        for title in LinkMenuItem.allCases.map(\.title) {
            let words = title.split(separator: " ")
            #expect(!words.isEmpty, "\(title)")
            for (index, word) in words.enumerated() {
                let isMinor = index > 0 && minor.contains(word)
                #expect(isMinor || word.first!.isUppercase, "\(title): \(word)")
            }
        }
    }
}
