import os

// Pop-ups a page opens without a tap (docs/decisions.md, "Pop-ups: held back without a tap, said
// once, allowed per site").
extension Signposts {
    /// Event: the browser refused a page's pop-up for want of a tap. The message is what Plain
    /// did: "opened: site allowed", "told N" (the notice showed), "not shown N" (nothing could
    /// show it: another tab, a sheet), "held N" (the notice already showed for this page load).
    public static let popupHeld: StaticString = "popup.held"
    /// Event: the notice's Open, the last pop-up held back opening as a child tab.
    public static let popupOpen: StaticString = "popup.open"
    /// Event: a site's pop-ups were allowed or taken back (Site Settings, the notice's menu).
    public static let popupsAllowedChange: StaticString = "popup.allowSite"
    /// Event: the notice showed over the chrome ("Pop-up blocked · Open").
    public static let popupNotice: StaticString = "popup.notice"
}
