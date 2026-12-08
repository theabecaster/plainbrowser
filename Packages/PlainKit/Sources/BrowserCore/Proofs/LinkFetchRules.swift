import Foundation

/// Which addresses a card fetch may reach (docs/research/messages.md §6, "How a card is built",
/// step 2): HTTPS only, never an IP literal, a single-label name or a local name.
public enum LinkFetchRules {
    public static let maxRedirects = 5
    /// The whole build, fetches and image included.
    public static let totalSeconds: Double = 8
    /// The most of a page read (its `<head>` is all that is parsed).
    public static let pageBytes = 2 * 1024 * 1024
    /// The most of an image read before decoding.
    public static let imageBytes = 8 * 1024 * 1024
    /// The longest side any fetched image is decoded to (Signal-iOS's cap).
    public static let imagePixels = 2400
    /// The longest side of a card's picture: a card is at most 360 pt wide, 1080 px at 3x. The
    /// platforms' own preview pictures are this size or smaller (Instagram's Open Graph image is
    /// 640 px, YouTube's oEmbed thumbnail 480 px; measured 2026-12-05), so a card's picture is
    /// decoded small and never upscaled; a page with a large `og:image` is decoded down to this.
    public static let cardPixels = 1080
    /// Declared sizes past this many pixels are refused before decoding.
    public static let maxDeclaredPixels = 60_000_000
    /// The most pixels of a picture ImageIO decodes whole to make a thumbnail (GIF, WebP and any
    /// format not in `streamedThumbnailTypes`): its whole bitmap is in memory for a moment, 4
    /// bytes a pixel and more. Measured 2026-12-08 (macOS 27 ImageIO, 1080 px thumbnail): a
    /// 7000 x 7000 GIF peaked at +382 MB and a WebP at +195 MB, while JPEG, PNG, HEIC, AVIF,
    /// TIFF and BMP of the same size stayed at +11 to +26 MB. 16 MP (a 64 MB bitmap) in the app.
    public static let maxWholeDecodePixels = 16_000_000
    /// The same in the Share extension, which iOS ends near 120 MB (budget: 60 MB peak,
    /// docs/research/messages-placement.md §4): 2048 x 2048, about +40 MB for a GIF. Larger
    /// GIF and WebP pictures leave the card without one; a card needs only 1080 px.
    public static let shareExtensionWholeDecodePixels = 2048 * 2048
    /// The formats ImageIO thumbnails without decoding the whole picture (measured as above).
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
