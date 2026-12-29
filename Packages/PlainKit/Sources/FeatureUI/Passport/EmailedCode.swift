#if os(iOS)
import SwiftUI

extension View {
    /// The field of the emailed 6-digit code: the code from Mail over the keys, and the number pad. On an iPad
    /// that pad is a popover, which covers what stands above the field and takes the first tap on any button
    /// (review walk, 2026-12-29): there the full keyboard at its numbers, without word suggestions. The device
    /// decides, not the window: a narrow iPad window gets the popover too.
    func emailedCodeField() -> some View {
        textContentType(.oneTimeCode)
            .keyboardType(UIDevice.current.userInterfaceIdiom == .pad ? .numbersAndPunctuation : .numberPad)
            .autocorrectionDisabled()
    }
}
#endif
