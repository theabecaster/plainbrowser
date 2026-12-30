import Foundation

// Messages' safety values (docs/messages-moderation.md, docs/decisions.md "Messages: safety").
// Each is Plain's decision, with its reason; none is a setting.
extension FixedChoices {
    // MARK: Who can reach you

    /// There is no "who can add me" setting: a stranger can send one request (one text message
    /// until you accept), a group add by someone you have not accepted becomes a request too, and a
    /// request gets one quiet notification at most. That already keeps strangers quiet.
    public static let messagesRequestsFromAnyone = true

    // MARK: Reports (moderation §5.1)

    /// At most 10 messages chosen per report: enough to show a pattern, small enough to review.
    public static let messagesReportChosenMax = 10
    /// At most 5 people named per report: the server refuses more.
    public static let messagesReportAccountsMax = 5
    /// Context: up to 20 messages around each chosen one, 10 before and 10 after, so the owner
    /// reads it as it was said (plan §10).
    public static let messagesReportContextEachSide = 10
    /// At most 40 context messages per report (50 items in all with the chosen ones).
    public static let messagesReportContextMax = 40
    /// The note: 280 Unicode scalars and 1,120 UTF-8 bytes, the server's limits.
    public static let messagesReportNoteScalars = 280
    public static let messagesReportNoteBytes = 1120
    /// "Report sent. Thank you." stays this long before the sheet closes: long enough to read, short
    /// enough not to wait on.
    public static let messagesReportDoneHold: Duration = .milliseconds(900)
    /// Where the ban notice sends people with a question or an appeal: the support page on the web
    /// host of the build's own server, so Plain Dev never sends a dev account to production.
    public static func messagesSupportURL(webHost: String) -> URL { URL(string: "https://\(webHost)/support")! }
    /// The privacy policy and the terms of use (docs/privacy.md, docs/terms.md, served as
    /// `/privacy` and `/terms` by the build's own web host). `?lang=es` opens the Spanish courtesy
    /// translation; the English governs.
    public static func privacyPolicyURL(webHost: String, language: String? = appLanguage) -> URL {
        legalURL("https://\(webHost)/privacy", language: language)
    }
    public static func termsURL(webHost: String, language: String? = appLanguage) -> URL {
        legalURL("https://\(webHost)/terms", language: language)
    }
    /// The page about managing a site's comments, which Send to Someone's text ends with: in Spanish
    /// from a Spanish app, whose words around it are Spanish too.
    public static func sitePageURL(language: String? = appLanguage) -> URL {
        legalURL("https://plainbrowser.com/site", language: language)
    }
    /// The language the app runs in ("en", "es"): the first of the user's languages Plain has.
    public static var appLanguage: String? { Bundle.main.preferredLocalizations.first }
    /// The languages the legal pages and the site page have a translation in.
    static let legalTranslations: Set<String> = ["es"]
    static func legalURL(_ address: String, language: String?) -> URL {
        let code = language.map { String($0.prefix(2)) }
        guard let code, legalTranslations.contains(code) else { return URL(string: address)! }
        return URL(string: address + "?lang=" + code)!
    }
}
