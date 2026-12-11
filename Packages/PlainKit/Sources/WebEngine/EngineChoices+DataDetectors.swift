#if canImport(UIKit)
import WebKit

extension EngineChoices {
    /// What WebKit turns into tappable links in a page's text (docs/decisions.md, "Phone numbers
    /// and addresses in pages"): phone numbers (Call, Message, Add to Contacts), addresses (Maps),
    /// dates and times (Create Event) and flight numbers (the flight's status), as Safari does. A
    /// tap or a long press shows the system's own menu for it.
    ///
    /// Left out: shipment tracking numbers, whose all-digit forms (FedEx's 12 and 15 digits, USPS's
    /// 20 to 22) are also what order, invoice and account numbers look like, so plain numbers would
    /// turn into links; bare web addresses in text (sites link their own, and a detected one could
    /// split a page's own link); and Look Up suggestions, which underline ordinary words. A page
    /// can still turn any of it off for itself (`<meta name="format-detection">`), as in Safari.
    public static let dataDetectorTypes: WKDataDetectorTypes = [.phoneNumber, .address, .calendarEvent, .flightNumber]
}
#endif
