import Foundation

/// The spellings a form may want for a state or a country: a text field takes what the user
/// saved, a list of choices may hold the code or the name.
enum Regions {
    /// US states, DC and the Canadian provinces: the lists most checkout forms carry as a select.
    static let states: [(code: String, name: String)] = [
        ("AL", "Alabama"), ("AK", "Alaska"), ("AZ", "Arizona"), ("AR", "Arkansas"), ("CA", "California"),
        ("CO", "Colorado"), ("CT", "Connecticut"), ("DE", "Delaware"), ("DC", "District of Columbia"),
        ("FL", "Florida"), ("GA", "Georgia"), ("HI", "Hawaii"), ("ID", "Idaho"), ("IL", "Illinois"),
        ("IN", "Indiana"), ("IA", "Iowa"), ("KS", "Kansas"), ("KY", "Kentucky"), ("LA", "Louisiana"),
        ("ME", "Maine"), ("MD", "Maryland"), ("MA", "Massachusetts"), ("MI", "Michigan"), ("MN", "Minnesota"),
        ("MS", "Mississippi"), ("MO", "Missouri"), ("MT", "Montana"), ("NE", "Nebraska"), ("NV", "Nevada"),
        ("NH", "New Hampshire"), ("NJ", "New Jersey"), ("NM", "New Mexico"), ("NY", "New York"),
        ("NC", "North Carolina"), ("ND", "North Dakota"), ("OH", "Ohio"), ("OK", "Oklahoma"), ("OR", "Oregon"),
        ("PA", "Pennsylvania"), ("PR", "Puerto Rico"), ("RI", "Rhode Island"), ("SC", "South Carolina"),
        ("SD", "South Dakota"), ("TN", "Tennessee"), ("TX", "Texas"), ("UT", "Utah"), ("VT", "Vermont"),
        ("VA", "Virginia"), ("WA", "Washington"), ("WV", "West Virginia"), ("WI", "Wisconsin"), ("WY", "Wyoming"),
        ("AB", "Alberta"), ("BC", "British Columbia"), ("MB", "Manitoba"), ("NB", "New Brunswick"),
        ("NL", "Newfoundland and Labrador"), ("NS", "Nova Scotia"), ("NT", "Northwest Territories"),
        ("NU", "Nunavut"), ("ON", "Ontario"), ("PE", "Prince Edward Island"), ("QC", "Quebec"),
        ("SK", "Saskatchewan"), ("YT", "Yukon"),
    ]

    static func spellings(ofState state: String) -> [String] {
        let typed = state.trimmingCharacters(in: .whitespaces)
        guard !typed.isEmpty else { return [] }
        let found = states.first {
            $0.code.caseInsensitiveCompare(typed) == .orderedSame || $0.name.caseInsensitiveCompare(typed) == .orderedSame
        }
        guard let found else { return [typed] }
        return [typed, found.code, found.name].reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
    }

    private static let english = Locale(identifier: "en_US")

    /// Names people and forms use that the system's region names don't list.
    private static let aliases: [String: [String]] = [
        "US": ["USA", "United States of America", "U.S.", "U.S.A.", "America"],
        "GB": ["UK", "Great Britain", "U.K.", "England"],
        "DE": ["Deutschland"], "ES": ["España", "Espana"], "FR": ["France"], "IT": ["Italia"],
        "NL": ["Nederland", "The Netherlands"], "BR": ["Brasil"], "MX": ["México"], "CH": ["Schweiz", "Suisse"],
        "AT": ["Österreich"], "KR": ["Korea", "Republic of Korea"], "RU": ["Russian Federation"],
    ]

    /// The two-letter code of what the user typed or a form sent ("United States", "usa", "US"),
    /// nil when Plain doesn't know it.
    static func countryCode(for text: String) -> String? {
        let typed = text.trimmingCharacters(in: .whitespaces)
        guard !typed.isEmpty else { return nil }
        let upper = typed.uppercased()
        let regions = Locale.Region.isoRegions.map(\.identifier).filter { $0.count == 2 }
        if upper.count == 2, regions.contains(upper) { return upper }
        func same(_ a: String, _ b: String) -> Bool { a.compare(b, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
        if let alias = aliases.first(where: { $0.value.contains { same($0, typed) } }) { return alias.key }
        return regions.first { code in
            [english.localizedString(forRegionCode: code), Locale.current.localizedString(forRegionCode: code)]
                .compactMap { $0 }.contains { same($0, typed) }
        }
    }

    static func spellings(ofCountry country: String) -> [String] {
        let typed = country.trimmingCharacters(in: .whitespaces)
        guard !typed.isEmpty else { return [] }
        guard let code = countryCode(for: typed) else { return [typed] }
        // A text field gets the name, as people write it on an envelope; a list finds any of them.
        let name = english.localizedString(forRegionCode: code) ?? typed
        let all = [name, code, Locale.current.localizedString(forRegionCode: code) ?? name] + (aliases[code] ?? [])
        return all.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
    }

    /// The country's name for Settings.
    static func countryName(_ country: String) -> String {
        guard let code = countryCode(for: country) else { return country }
        return Locale.current.localizedString(forRegionCode: code) ?? country
    }
}
