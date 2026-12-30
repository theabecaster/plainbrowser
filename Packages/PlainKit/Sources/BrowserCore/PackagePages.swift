import Foundation

/// A carrier's own tracking page with the code in its address: the pill's package glyph adds that
/// code to Packages. Read from the address alone, never from the page. The sources of the shapes
/// are in docs/decisions.md, "Packages from a carrier's page". The shell runs it off the main
/// thread, once per address.
public enum PackagePages {
    /// Where the code sits in a carrier's address.
    enum Place {
        /// A query item, by any of these names (case ignored); a list ("A,B") gives its first.
        case query([String])
        /// The path segment after this one ("/tracking/<code>").
        case pathAfter(String)
        /// The fragment's own query item ("#/search?searchFor=<code>").
        case fragmentQuery(String)
        /// The fragment's path segment after this one ("#/tracking-results/<code>").
        case fragmentPathAfter(String)
    }

    struct Shape {
        let carrier: PackageCarrier
        /// Matched whole or as a subdomain's parent ("ups.com" takes "www.ups.com"), never as a
        /// part of another name ("notups.com", "ups.com.example").
        let host: String
        /// The tracking page's route, by the path's whole segments (lowercased, each decoded once),
        /// so "/trackanything" is not "/track".
        let route: @Sendable ([String]) -> Bool
        let place: Place
    }

    private static func starts(_ prefix: String...) -> @Sendable ([String]) -> Bool {
        { segments in segments.count >= prefix.count && Array(segments.prefix(prefix.count)) == prefix }
    }

    /// Every carrier page Plain reads a code from. Estafeta, Correos de México and Correo Argentino
    /// take the code in a form only, never in the address.
    static let shapes: [Shape] = [
        // `trackNums` and `InquiryNumber1` are the older WebTracking pages', which still answer.
        Shape(carrier: .ups, host: "ups.com", route: { starts("track")($0) || starts("webtracking")($0) },
              place: .query(["tracknum", "trackNums", "InquiryNumber1"])),
        // The action also comes as `.action` or `_input`, and lists several codes with commas.
        Shape(carrier: .usps, host: "tools.usps.com", route: { $0.count == 2 && $0[0] == "go" && $0[1].hasPrefix("trackconfirmaction") },
              place: .query(["tLabels"])),
        // Plain's template `/fedextrack/?trknbr=` redirects to `/wtrk/track/?trknbr=`; the older
        // `/apps/fedextrack/?tracknumbers=` to `/fedextrack/?tracknumbers=`.
        Shape(carrier: .fedex, host: "fedex.com", route: { starts("fedextrack")($0) || starts("wtrk", "track")($0) || starts("apps", "fedextrack")($0) },
              place: .query(["trknbr", "tracknumbers"])),
        // Its tracking pages under any country and language
        // (`/global-en/home/tracking/tracking-express.html`).
        Shape(carrier: .dhl, host: "dhl.com", route: { $0.contains("tracking") }, place: .query(["tracking-id"])),
        Shape(carrier: .amazon, host: "track.amazon.com", route: { $0.count == 2 && $0[0] == "tracking" }, place: .pathAfter("tracking")),
        Shape(carrier: .correos, host: "correos.es", route: { $0.contains("localizador") }, place: .query(["tracking-number"])),
        Shape(carrier: .canadaPost, host: "canadapost-postescanada.ca", route: starts("track-reperage"), place: .fragmentQuery("searchFor")),
        Shape(carrier: .post("GB"), host: "royalmail.com", route: starts("track-your-item"), place: .fragmentPathAfter("tracking-results")),
        Shape(carrier: .post("DE"), host: "dhl.de", route: { $0.last == "verfolgen.html" }, place: .query(["piececode"])),
        // Also its English page, `/outils/track-a-parcel?code=`.
        Shape(carrier: .post("FR"), host: "laposte.fr", route: { starts("outils", "suivre-vos-envois")($0) || starts("outils", "track-a-parcel")($0) },
              place: .query(["code"])),
    ]

    /// The code `url` tracks when it is one of the carriers' tracking pages with a code in it; nil
    /// for anything else.
    public static func code(in url: URL?) -> PackageCode? {
        guard var url else { return nil }
        #if DEBUG
        if let stood = PackagePagesTestSite.carrierURL(for: url) { url = stood }
        #endif
        guard url.scheme?.lowercased() == "https",
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = parts.host?.lowercased(), !host.isEmpty
        else { return nil }
        let route = segments(parts.percentEncodedPath).map { $0.lowercased() }
        for shape in shapes where matches(host, shape.host) && shape.route(route) {
            guard let value = value(in: parts, at: shape.place), let code = accepted(value, carrier: shape.carrier) else { continue }
            return code
        }
        return nil
    }

    static func matches(_ host: String, _ site: String) -> Bool {
        host == site || host.hasSuffix("." + site)
    }

    /// The raw value at `place`, its first when the carrier lists several. Every piece is cut out
    /// of the address as written, then decoded once: an encoded "/", "&" or "#" inside a value
    /// never makes a segment or a parameter of its own.
    static func value(in parts: URLComponents, at place: Place) -> String? {
        let raw: String?
        switch place {
        case .query(let names):
            raw = item(in: parts.percentEncodedQueryItems, names: names)
        case .pathAfter(let segment):
            raw = after(segment, in: segments(parts.percentEncodedPath))
        case .fragmentQuery(let name):
            guard let fragment = parts.percentEncodedFragment, let inner = URLComponents(string: fragment) else { return nil }
            raw = item(in: inner.percentEncodedQueryItems, names: [name])
        case .fragmentPathAfter(let segment):
            guard let fragment = parts.percentEncodedFragment else { return nil }
            let path = fragment.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? fragment
            raw = after(segment, in: segments(path))
        }
        guard let raw else { return nil }
        let first = raw.split(separator: ",").first.map(String.init) ?? raw
        return first.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The first non-empty value of any of `names` (case ignored), decoded once.
    private static func item(in items: [URLQueryItem]?, names: [String]) -> String? {
        let wanted = Set(names.map { $0.lowercased() })
        guard let encoded = items?.first(where: { wanted.contains($0.name.lowercased()) && !($0.value ?? "").isEmpty })?.value else { return nil }
        return encoded.removingPercentEncoding
    }

    private static func segments(_ encodedPath: String) -> [String] {
        encodedPath.split(separator: "/", omittingEmptySubsequences: true).compactMap { String($0).removingPercentEncoding }
    }

    /// The segment right after `segment` ("/tracking/TBA…" gives "TBA…").
    private static func after(_ segment: String, in pieces: [String]) -> String? {
        guard let index = pieces.firstIndex(where: { $0.caseInsensitiveCompare(segment) == .orderedSame }), index + 1 < pieces.count
        else { return nil }
        return pieces[index + 1]
    }

    /// `value` as a code of `carrier`, by the rules Add Package uses (`PackageCodes.typed`). The
    /// page is the carrier's, so the carrier is the page's whatever form the code takes (a USPS
    /// page can track a Chinese post's S10 code).
    static func accepted(_ value: String, carrier: PackageCarrier) -> PackageCode? {
        guard !value.isEmpty, value.utf16.count <= FixedChoices.packagePageValueLimit, let typed = PackageCodes.typed(value) else { return nil }
        // The whole value is the code, not a code inside other words.
        let key = PackageCodes.key(value)
        guard typed.key == key, key.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
        return PackageCode(range: NSRange(location: 0, length: key.utf16.count), written: key, key: key, carrier: carrier, isStrong: typed.isStrong)
    }
}

#if DEBUG
/// A local stand-in for the carriers' sites in UI tests (Debug builds, `-PlainPackagePagesTestSite
/// <origin>`): `<origin>/carrier/<carrier host>/<path>` is that carrier's address. Nil everywhere
/// else.
public enum PackagePagesTestSite {
    /// `http://localhost:<port>`, without a trailing slash.
    nonisolated(unsafe) public static var origin: String?

    static func carrierURL(for url: URL) -> URL? {
        guard let origin, url.absoluteString.hasPrefix(origin + "/carrier/") else { return nil }
        return URL(string: "https://" + url.absoluteString.dropFirst(origin.count + "/carrier/".count))
    }
}
#endif
