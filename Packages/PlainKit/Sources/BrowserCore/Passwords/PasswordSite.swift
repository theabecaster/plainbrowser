import Foundation

/// The site a saved login belongs to: `https`, one host, one port
/// (docs/research/passwords-design.md, "Matching"; `FixedChoices.passwordsMatchExactSite`).
///
/// One function makes the key, for saving and for matching, so the two can never disagree.
/// Anything it is not sure about is no site at all: no login is kept or offered there.
public struct PasswordSite: Hashable, Sendable {
    /// The host: lowercase ASCII (an international name in its `xn--` form, as the engine gives
    /// it); an IPv6 address in its one short spelling, without its brackets. A host written with
    /// a trailing dot is another origin to the web and is no site here.
    public let host: String
    /// Nil for 443.
    public let port: Int?

    /// `https://host`, or `https://host:port` when the port is not 443; an IPv6 host in brackets.
    public var key: String {
        let name = host.contains(":") ? "[\(host)]" : host
        return port.map { "https://\(name):\($0)" } ?? "https://\(name)"
    }

    /// The site of a page or frame address, or nil when no login may be kept for it: not
    /// `https`, no host, a host with anything but letters, digits, `-`, `_` and `.` in it (an
    /// IPv6 address aside), a port that is not a port, or a user name or password in the address.
    public init?(url: URL) {
        // Every part from one parse of the address, so no two parsers can disagree about it.
        guard let components = NSURLComponents(url: url, resolvingAgainstBaseURL: true) else { return nil }
        guard components.scheme?.lowercased() == "https" else { return nil }
        guard components.percentEncodedUser == nil, components.percentEncodedPassword == nil else { return nil }
        // The host as it goes on the wire: an international name in its `xn--` form.
        // (`URL.host` gives such a name back in Unicode.)
        guard let written = components.encodedHost?.lowercased(), !written.isEmpty else { return nil }
        if written.hasPrefix("[") || written.contains(":") {
            var literal = written
            if literal.hasPrefix("["), literal.hasSuffix("]") { literal = String(literal.dropFirst().dropLast()) }
            guard let address = Self.ipv6(literal) else { return nil }
            host = address
        } else {
            guard Self.isName(written) else { return nil }
            host = written
        }
        if components.rangeOfPort.location != NSNotFound {
            // Port text that is not a number in range (an overflow reads as "no port") is no site.
            guard let port = components.port?.intValue, (1...65535).contains(port) else { return nil }
            self.port = port == 443 ? nil : port
        } else {
            port = nil
        }
    }

    /// The site a stored key names, or nil when it is not exactly a key this type makes.
    public init?(key: String) {
        guard let url = URL(string: key), let site = PasswordSite(url: url), site.key.utf8.elementsEqual(key.utf8) else { return nil }
        self = site
    }

    public static func == (left: PasswordSite, right: PasswordSite) -> Bool {
        left.port == right.port && left.host.utf8.elementsEqual(right.host.utf8)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(port)
        for byte in host.utf8 { hasher.combine(byte) }
    }

    /// A real IPv6 address in the one spelling the system writes (RFC 5952), or nil: so two
    /// spellings of one address are one site, and a string of colons is none. No zone.
    private static func ipv6(_ text: String) -> String? {
        var address = in6_addr()
        guard text.utf8.allSatisfy({ $0 != 0x25 }), inet_pton(AF_INET6, text, &address) == 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &address, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        let written = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: written, as: UTF8.self).lowercased()
    }

    private static func isName(_ host: String) -> Bool {
        guard host.utf8.count <= 253 else { return false }
        var labelLength = 0
        for byte in host.utf8 {
            switch byte {
            case 0x2E:
                guard labelLength > 0 else { return false }
                labelLength = 0
            case 0x30...0x39, 0x61...0x7A, 0x2D, 0x5F:
                labelLength += 1
                guard labelLength <= 63 else { return false }
            default:
                return false
            }
        }
        return labelLength > 0
    }
}
