#if canImport(UIKit)
import WebKit

extension EngineChoices {
    /// What WebKit turns into tappable links in a page's text (docs/decisions.md, "Phone numbers
    /// and addresses in pages").
    ///
    /// Left out: shipment tracking numbers, whose all-digit forms are also what order, invoice and
    /// account numbers look like; bare web addresses (a detected one could split a page's own
    /// link); and Look Up suggestions, which underline ordinary words. A page can turn any of it
    /// off for itself (`<meta name="format-detection">`).
    public static let dataDetectorTypes: WKDataDetectorTypes = [.phoneNumber, .address, .calendarEvent, .flightNumber]
}
#endif
