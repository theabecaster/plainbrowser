import Foundation

/// A carrier's own tracking page with the code in its address (packages-from-page, owner
/// 2026-12-19): the pill's package glyph adds that code to Packages. Read from the address alone,
/// never from the page: each shape below is Plain's own template (`PackageCarrier.table`)
/// reversed, or a shape the carrier itself redirects to or links with, each with its source in
/// docs/decisions.md, "Packages from a carrier's page". Pure and synchronous; the shell runs it
/// off the main thread, once per address.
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
        /// The site's host, matched whole or as a subdomain's parent ("ups.com" takes
        /// "www.ups.com"), never as a part of another name ("notups.com", "ups.com.example").
        let host: String
        /// Lowercased path prefixes the tracking page lives under (any of them).
        let paths: [String]
        let place: Place
    }

    /// Every carrier page Plain reads a code from. Estafeta, Correos de México and Correo
    /// Argentino take the code in a form only, never in the address, so they have none.
    static let shapes: [Shape] = [
        // UPS: Plain's template `/track?tracknum=`; ups.com keeps `tracknum` when it adds
        // `loc=` and `requester=`; the older WebTracking page's `trackNums` and
        // `InquiryNumber1` still answer (200).
        Shape(carrier: .ups, host: "ups.com", paths: ["/track", "/webtracking"], place: .query(["tracknum", "trackNums", "InquiryNumber1"])),
        // USPS: Plain's template, which lists several codes with commas.
        Shape(carrier: .usps, host: "tools.usps.com", paths: ["/go/trackconfirmaction"], place: .query(["tLabels"])),
        // FedEx: Plain's template `/fedextrack/?trknbr=` redirects (301) to `/wtrk/track/?trknbr=`;
        // the older `/apps/fedextrack/?tracknumbers=` redirects to `/fedextrack/?tracknumbers=`.
        Shape(
            carrier: .fedex, host: "fedex.com", paths: ["/fedextrack", "/wtrk/track", "/apps/fedextrack"],
            place: .query(["trknbr", "tracknumbers"])
        ),
        // DHL: Plain's template, under any country and language (`/us-en/home/tracking/…`).
        Shape(carrier: .dhl, host: "dhl.com", paths: ["/"], place: .query(["tracking-id"])),
        // Amazon: Plain's template.
        Shape(carrier: .amazon, host: "track.amazon.com", paths: ["/tracking/"], place: .pathAfter("tracking")),
        // Correos (Spain): Plain's template, under any language (`/es/en/…`).
        Shape(carrier: .correos, host: "correos.es", paths: ["/"], place: .query(["tracking-number"])),
        // Canada Post: Plain's template; the code is in the fragment, read by the page's script.
        Shape(carrier: .canadaPost, host: "canadapost-postescanada.ca", paths: ["/track-reperage"], place: .fragmentQuery("searchFor")),
        // Royal Mail: Plain's template, the code in the fragment.
        Shape(carrier: .post("GB"), host: "royalmail.com", paths: ["/track-your-item"], place: .fragmentPathAfter("tracking-results")),
        // Deutsche Post (DHL Paket): Plain's template.
        Shape(carrier: .post("DE"), host: "dhl.de", paths: ["/"], place: .query(["piececode"])),
        // La Poste: Plain's template, and its English page `/outils/track-a-parcel?code=`.
        Shape(
            carrier: .post("FR"), host: "laposte.fr", paths: ["/outils/suivre-vos-envois", "/outils/track-a-parcel"], place: .query(["code"])
        ),
    ]

    /// The code `url` tracks, when it is one of the carriers' tracking pages with a code in it, as
    /// that carrier's; nil for anything else (the carrier's home page, its tracking page with no
    /// code, another site, a value that is no code).
    public static func code(in url: URL?) -> PackageCode? {
        guard var url else { return nil }
        #if DEBUG
        if let stood = PackagePagesTestSite.carrierURL(for: url) { url = stood }
        #endif
        guard url.scheme?.lowercased() == "https",
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = parts.host?.lowercased(), !host.isEmpty
        else { return nil }
        let path = parts.path.lowercased()
        for shape in shapes where matches(host, shape.host) && shape.paths.contains(where: { path.hasPrefix($0) }) {
            guard let value = value(in: parts, at: shape.place), let code = accepted(value, carrier: shape.carrier) else { continue }
            return code
        }
        return nil
    }

    /// The host is the site's or one of its subdomains.
    static func matches(_ host: String, _ site: String) -> Bool {
        host == site || host.hasSuffix("." + site)
    }

    /// The raw value at `place`, its first when the carrier lists several.
    static func value(in parts: URLComponents, at place: Place) -> String? {
        let raw: String?
        switch place {
        case .query(let names):
            let wanted = Set(names.map { $0.lowercased() })
            raw = parts.queryItems?.first { wanted.contains($0.name.lowercased()) && !($0.value ?? "").isEmpty }?.value
        case .pathAfter(let segment):
            raw = after(segment, in: parts.path)
        case .fragmentQuery(let name):
            guard let fragment = parts.fragment, let inner = URLComponents(string: fragment) else { return nil }
            raw = inner.queryItems?.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
        case .fragmentPathAfter(let segment):
            guard let fragment = parts.fragment else { return nil }
            raw = after(segment, in: URLComponents(string: fragment)?.path ?? fragment)
        }
        guard let raw else { return nil }
        let first = raw.split(separator: ",").first.map(String.init) ?? raw
        return (first.removingPercentEncoding ?? first).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The path segment right after `segment` ("/tracking/TBA…" gives "TBA…").
    private static func after(_ segment: String, in path: String) -> String? {
        let pieces = path.split(separator: "/", omittingEmptySubsequences: true)
        guard let index = pieces.firstIndex(where: { $0.caseInsensitiveCompare(segment) == .orderedSame }), index + 1 < pieces.count
        else { return nil }
        return String(pieces[index + 1])
    }

    /// `value` as a code of `carrier`: shaped as a code by the rules Add Package uses
    /// (`PackageCodes.typed`: a known form with its check, or one run of letters and digits of a
    /// code's length), letters and digits only. The page is the carrier's, so the carrier is
    /// the page's whatever form the code takes (a USPS page tracking a Chinese post's S10 code
    /// is USPS's to track).
    static func accepted(_ value: String, carrier: PackageCarrier) -> PackageCode? {
        guard !value.isEmpty, value.utf16.count <= 64, let typed = PackageCodes.typed(value) else { return nil }
        // The whole value is the code, not a code inside other words.
        let key = PackageCodes.key(value)
        guard typed.key == key, key.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
        return PackageCode(range: NSRange(location: 0, length: key.utf16.count), written: key, key: key, carrier: carrier, isStrong: typed.isStrong)
    }
}

#if DEBUG
/// A local stand-in for the carriers' sites in UI tests (Debug builds, `-PlainPackagePagesTestSite
/// <origin>`): `<origin>/carrier/<carrier host>/<path>` is that carrier's address, so the pill's
/// package glyph is tested with no network. Nil everywhere but an isolated UI test run.
public enum PackagePagesTestSite {
    /// `http://localhost:<port>`, without a trailing slash.
    nonisolated(unsafe) public static var origin: String?

    static func carrierURL(for url: URL) -> URL? {
        guard let origin, url.absoluteString.hasPrefix(origin + "/carrier/") else { return nil }
        return URL(string: "https://" + url.absoluteString.dropFirst(origin.count + "/carrier/".count))
    }
}
#endif
