import Foundation
import Intelligence
import Messages

/// The countdown card's short text maker: Apple's on-device model where this OS has it, nothing elsewhere
/// (the card then cuts the text at a word). It lives here because Intelligence and Messages don't know
/// each other.
public enum CountdownShortLabels {
    public static func onDevice() -> (any CountdownLabelShortening)? {
        #if canImport(FoundationModels)
        if #available(iOS 27, macOS 27, *) { return OnDevice() }
        #endif
        return nil
    }
}

#if canImport(FoundationModels)
@available(iOS 27, macOS 27, *)
private struct OnDevice: CountdownLabelShortening {
    let model = FoundationCountdownShortener()

    func shorten(_ text: String, maxCharacters: Int) async -> String? {
        await model.shorten(text, maxCharacters: maxCharacters)
    }
}
#endif
