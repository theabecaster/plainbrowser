#if canImport(UIKit)
import WebKit

/// Sign-in in web pages.
///
/// Passwords need no code: WebKit hands login fields to iOS AutoFill, and the engine keeps out of
/// its way (no input accessory, no keyboard overrides). The system shows AutoFill's Passwords
/// button on web fields only to apps with Apple's web-browser entitlement.
///
/// Passkeys need that entitlement (`com.apple.developer.web-browser`) too; Plain Dev signs without
/// it (`FixedChoices.passkeysEnabled`). Without it WebKit still exposes `PublicKeyCredential`, and
/// `getClientCapabilities()` even claims a platform authenticator, but every request fails, seconds
/// later or only at its timeout. So there the engine adds `passkeyFallback` to every frame:
/// - Feature checks say "no passkeys", so sites show their password sign-in instead of a passkey
///   button that can only fail.
/// - A passkey request a site makes anyway is refused at once with `NotAllowedError`, the error
///   WebKit would give later, and reported so the shell can say why. Silent (conditional) requests
///   go to WebKit untouched.
///
/// The overrides are `Proxy` objects around WebKit's own functions, so they keep their names and
/// still read as native code to sites that check.
struct SignInScripts {
    static let passkeyHandlerName = "plainPasskey"

    /// In the page's world: it changes what the page's own scripts see. Every frame, at document
    /// start, before any page script runs.
    let passkeyFallback: WKUserScript
    /// Relays the fallback's event to the engine, at most once a second per frame.
    let passkeyRelay: WKUserScript

    /// - Parameter token: makes the DOM event's name unguessable (one per pool), so a page can't
    ///   fire it to show Plain's toast. The fallback keeps its own references to `Reflect.apply`,
    ///   `dispatchEvent`, `CustomEvent` and `DOMException` from before any page script ran, so a
    ///   page can't intercept the name either.
    init(token: String = UUID().uuidString) {
        let event = "plain-passkey-\(token)"
        passkeyFallback = WKUserScript(
            source: Self.fallbackSource(event: event), injectionTime: .atDocumentStart, forMainFrameOnly: false,
            in: .page
        )
        passkeyRelay = WKUserScript(
            source: Self.relaySource(event: event), injectionTime: .atDocumentStart, forMainFrameOnly: false,
            in: UserScripts.world
        )
    }

    /// A modal request whose signal is already aborted goes to WebKit, which answers `AbortError`
    /// as the spec asks; only a live request is refused and reported.
    static func fallbackSource(event: String) -> String {
        """
        (() => {
          const PKC = window.PublicKeyCredential;
          if (!PKC) return;
          const apply = Reflect.apply;
          const dispatch = EventTarget.prototype.dispatchEvent;
          const Custom = CustomEvent;
          const Refusal = DOMException;
          const replace = (owner, name, apply) => {
            const original = owner[name];
            if (typeof original !== 'function') return;
            try {
              Object.defineProperty(owner, name, {
                value: new Proxy(original, { apply }), configurable: true, writable: true,
              });
            } catch (e) {}
          };
          const no = () => Promise.resolve(false);
          replace(PKC, 'isUserVerifyingPlatformAuthenticatorAvailable', no);
          replace(PKC, 'isConditionalMediationAvailable', no);
          const off = ['passkeyPlatformAuthenticator', 'userVerifyingPlatformAuthenticator',
            'hybridTransport', 'conditionalGet', 'conditionalCreate', 'conditionalMediation'];
          replace(PKC, 'getClientCapabilities', (target, self, args) =>
            apply(target, self, args).then((capabilities) => {
              for (const key of off) if (key in capabilities) capabilities[key] = false;
              return capabilities;
            }));
          // On the prototype: a property set on the `navigator.credentials` object itself is lost
          // when JavaScriptCore collects and remakes that DOM wrapper (measured: about half the
          // time on a fresh page), and WebKit's own `get` then runs.
          const credentials = window.CredentialsContainer && CredentialsContainer.prototype;
          if (!credentials) return;
          const refuse = (target, self, args) => {
            const options = args[0];
            if (!options || !options.publicKey || options.mediation === 'conditional'
              || (options.signal && options.signal.aborted)) {
              return apply(target, self, args);
            }
            apply(dispatch, document, [new Custom('\(event)')]);
            return Promise.reject(new Refusal('Passkeys are not available in this browser yet.', 'NotAllowedError'));
          };
          replace(credentials, 'get', refuse);
          replace(credentials, 'create', refuse);
        })();
        """
    }

    static func relaySource(event: String) -> String {
        """
        (() => {
          let last = 0;
          document.addEventListener('\(event)', () => {
            const now = Date.now();
            if (now - last < 1000) return;
            last = now;
            try { webkit.messageHandlers.\(passkeyHandlerName).postMessage(1); } catch (e) {}
          });
        })();
        """
    }
}

public protocol SignInPresenter: AnyObject {
    /// A page asked for a passkey and was refused, because this build has no web-browser
    /// entitlement. Returns whether the shell said so: the engine stops asking for that site, this
    /// launch, only once the user was told. Private tabs too. Default: false.
    func tab(_ tab: Tab, couldNotUsePasskeysOn site: String) -> Bool
}

extension SignInPresenter {
    public func tab(_ tab: Tab, couldNotUsePasskeysOn site: String) -> Bool { false }
}
#endif
