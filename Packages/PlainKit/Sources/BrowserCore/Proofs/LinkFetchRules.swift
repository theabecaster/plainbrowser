import Foundation

/// Which addresses a card fetch may reach: HTTPS only, never an IP literal, a single-label name or
/// a local name.
public enum LinkFetchRules {
    public static let maxRedirects = 5
    /// The whole build, fetches and image included.
    public static let totalSeconds: Double = 8
    /// The most of a page read (its `<head>` is all that is parsed).
    public static let pageBytes = 2 * 1024 * 1024
    /// The most of an image read before decoding.
    public static let imageBytes = 8 * 1024 * 1024
    /// The longest side any fetched image is decoded to.
    public static let imagePixels = 2400
    /// The longest side of a card's picture: a card is at most 360 pt wide, 1080 px at 3x.
    public static let cardPixels = 1080
    /// Declared sizes past this many pixels are refused before decoding.
    public static let maxDeclaredPixels = 60_000_000
    /// The most pixels of a picture ImageIO decodes whole to make a thumbnail (GIF, WebP and any
    /// format not in `streamedThumbnailTypes`): its whole bitmap is in memory for a moment, 4 bytes
    /// a pixel and more. 16 MP is a 64 MB bitmap.
    public static let maxWholeDecodePixels = 16_000_000
    /// The same in the Share extension, which iOS ends near 120 MB: about +40 MB for a GIF. Larger
    /// GIF and WebP pictures leave the card without one.
    public static let shareExtensionWholeDecodePixels = 2048 * 2048
    /// The formats ImageIO thumbnails without decoding the whole picture.
    public static let streamedThumbnailTypes: Set<String> = [
        "public.jpeg", "public.png", "public.heic", "public.heif", "public.avif", "public.tiff", "com.microsoft.bmp",
    ]

    public static func isAllowed(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host()?.lowercased(), !host.isEmpty else { return false }
        // IP literals: v6 (colons, brackets) and v4 (digits and dots only).
        if host.contains(":") || host.hasPrefix("[") { return false }
        if host.allSatisfy({ $0.isNumber || $0 == "." }) { return false }
        // A single label is a local name.
        let labels = host.split(separator: ".", omittingEmptySubsequences: true)
        guard labels.count >= 2 else { return false }
        let local = ["local", "localhost", "internal", "lan", "home", "intranet", "corp", "localdomain"]
        if let last = labels.last, local.contains(String(last)) { return false }
        if host.hasSuffix(".home.arpa") { return false }
        if url.port.map({ $0 != 443 }) == true { return false }
        return true
    }
}
