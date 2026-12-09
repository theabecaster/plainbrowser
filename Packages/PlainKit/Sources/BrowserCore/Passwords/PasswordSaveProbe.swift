import Foundation

/// The words of the device probe of iOS's own password saving
/// (docs/research/passwords-probe.md): what the Debug-only probe screen shows, as plain values
/// the tests read too. The screen itself is ShellUI's `PasswordSaveProbeController`.
///
/// Two questions, both only a phone can answer (the simulator has no AutoFill bar):
/// does `ASCredentialDataManager.save` work for a browser with the web-browser entitlement, and
/// does iOS 27.2 already ask by itself when a form with a password is sent in such a browser.
public enum PasswordSaveProbe {
    /// The launch argument that shows the probe (Debug builds only).
    public static let argument = "-PlainPasswordSaveProbe"

    /// The throwaway login the probe saves. `example.com` is reserved for examples (RFC 2606):
    /// nobody signs in there, so the entry it leaves in the phone's password manager is plainly
    /// a test's and easy to find and delete.
    public static let host = "example.com"
    public static let username = "plain-probe"

    /// Where the report is also written, in the app's temporary folder, so it can be read off
    /// the phone without a screenshot.
    public static let reportFileName = "password-probe.txt"

    public enum Identifier {
        public static let report = "passwords.probe"
        public static let save = "passwords.probe.save"
        public static let signInForm = "passwords.probe.signIn"
        public static let signUpForm = "passwords.probe.signUp"
        public static let sawPrompt = "passwords.probe.asked"
        public static let sawNothing = "passwords.probe.notAsked"
        public static let hide = "passwords.probe.hide"
        public static let show = "passwords.probe.show"
    }

    /// What an error from the system's save most likely means, by its domain and code. The
    /// names are `ASAuthorizationError`'s (iOS 27.2 SDK); what a missing entitlement throws is
    /// one of the things the probe is run to learn, so anything unlisted is shown as it came.
    public static func meaning(domain: String, code: Int) -> String {
        guard domain == "com.apple.AuthenticationServices.AuthorizationError" else {
            return "other error (not AuthenticationServices')"
        }
        switch code {
        case 1001: return "canceled: the person said no, or iOS had nothing to show"
        case 1000: return "unknown: iOS refused without a reason (entitlement or scope?)"
        case 1002: return "invalidResponse"
        case 1003: return "notHandled: no password manager took it (AutoFill off?)"
        case 1004: return "failed: iOS refused (entitlement or scope?)"
        case 1005: return "notInteractive: iOS wanted to ask and could not"
        default: return "code \(code): not one this probe knows"
        }
    }

    /// One line for the save call's end.
    public static func saveLine(error: (domain: String, code: Int, text: String)?, seconds: Double, wentInactive: Bool) -> String {
        let time = String(format: "%.1f s", seconds)
        let sheet = wentInactive ? "Plain went inactive during the call (a system sheet took over)" : "Plain stayed active (no system sheet seen)"
        guard let error else { return "save: returned without error after \(time); \(sheet)" }
        return "save: ERROR \(error.domain) \(error.code) (\(meaning(domain: error.domain, code: error.code))) \"\(error.text)\" after \(time); \(sheet)"
    }

    /// The two test forms, each a whole page. Loaded with `https://example.com/` as its address
    /// and no network: the page is this text.
    public enum Form: String, Sendable {
        /// Username and current password; a real form submission, to `about:blank` (nothing
        /// leaves the phone).
        case signIn
        /// New password and its confirmation; the page's script takes the submit and removes
        /// the form, as a sign-up sent by script does.
        case signUp
    }

    public static func page(_ form: Form) -> String {
        let fields: String
        let action: String
        switch form {
        case .signIn:
            fields = """
            <input id="probe-username" name="username" type="text" autocomplete="username" placeholder="Username" autocapitalize="none">
            <input id="probe-password" name="password" type="password" autocomplete="current-password" placeholder="Password">
            """
            action = #"<form id="probe-form" action="about:blank" method="post">"#
        case .signUp:
            fields = """
            <input id="probe-username" name="username" type="text" autocomplete="username" placeholder="Username" autocapitalize="none">
            <input id="probe-password" name="new-password" type="password" autocomplete="new-password" placeholder="New password">
            <input id="probe-confirm" name="confirm-password" type="password" autocomplete="new-password" placeholder="Confirm password">
            """
            action = #"<form id="probe-form" data-script="1">"#
        }
        return """
        <!doctype html><html><head><meta name="viewport" content="width=device-width, initial-scale=1">
        <title>Plain probe: \(form.rawValue)</title>
        <style>body{font:17px -apple-system;margin:16px}input,button{font:inherit;display:block;width:100%;box-sizing:border-box;margin:8px 0;padding:10px}</style>
        </head><body>
        <p id="probe-title">\(form == .signIn ? "Sign in" : "Create account") (probe, \(host))</p>
        \(action)
        \(fields)
        <button id="probe-submit" type="submit">\(form == .signIn ? "Sign In" : "Sign Up")</button>
        </form>
        <script>
        const say = (what) => window.webkit.messageHandlers.probe.postMessage(what);
        const form = document.getElementById('probe-form');
        for (const field of form.querySelectorAll('input')) {
          // Never a value: only that the field changed, and how the browser says it changed.
          field.addEventListener('input', (event) => say('field ' + field.id + ' changed (' + (event.inputType || 'no inputType') + ')'));
        }
        form.addEventListener('submit', (event) => {
          say('\(form.rawValue) form sent');
          if (form.dataset.script) {
            event.preventDefault();
            form.remove();
            document.getElementById('probe-title').textContent = 'Signed up (the form is gone)';
          }
        });
        </script></body></html>
        """
    }
}
