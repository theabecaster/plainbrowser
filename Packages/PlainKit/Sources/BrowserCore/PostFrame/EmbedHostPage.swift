import Foundation

/// Plain's local host page around an official embed (docs/research/messages.md §6, "Rules for the
/// post frame"): a fixed template per platform, loaded with base URL `https://plainbrowser.com/`
/// so the embed sees Plain's page as its parent (YouTube needs that Referer; TikTok refuses a
/// direct load). The page makes no request of its own; the embed is never restyled, hidden or
/// scripted. Its one script (`bridge`) runs in its own content world and only listens.
/// The post frame (`WebEngine.PostFrame`) and the Debug proofs load it.
public struct EmbedHostPage: Sendable {
    /// The base URL the host page loads under.
    public static var baseURL: URL {
        #if DEBUG
        // The test site's embeds are its own pages: the host page shares their origin.
        if let origin = PostViewTestSite.origin, let url = URL(string: origin + "/") { return url }
        #endif
        return URL(string: "https://plainbrowser.com/")!
    }
    /// The content world and message handler the bridge talks through.
    public static let worldName = "PlainEmbed"
    public static let handlerName = "plainEmbed"

    public let link: SocialLink
    /// The embed's own address (the iframe's `src`).
    public private(set) var embedURL: URL
    /// The only origin whose messages the bridge accepts.
    public private(set) var embedOrigin: String
    /// Width over height when no height message arrives (the fixed aspect ratio fallback).
    public let aspectRatio: Double
    /// Whether the embed sizes itself by message (Instagram's `MEASURE`).
    public let measuresItself: Bool
    /// Whether the embed, in the post frame, fills the frame as a player does (on the frame's
    /// black ground). False: it keeps its own size at full width on Plain's ground (a post that
    /// measures itself, Facebook's landscape video, whose player letterboxes in black when
    /// stretched).
    public let fillsFrame: Bool
    /// The embed is white in Plain's light and dark look alike (Instagram's takes no theme): the
    /// frame carries that white on below the post, so the post ends in no hard edge above the bar.
    /// The other posts take Plain's look and keep Plain's ground under them.
    public var isAlwaysWhite: Bool { link.platform == .instagram }
    /// Whether WebKit itself holds the embed's media until a touch in it
    /// (`mediaTypesRequiringUserActionForPlayback`). True for Instagram and YouTube. False for
    /// TikTok: its player starts the video's sound a moment after the tap's event has ended (it
    /// waits for the video's data), and WebKit, asked to see the touch in that very call, refuses
    /// the sound: on the Duo the video then ran without it (device runs of 2026-12-05). TikTok's
    /// player starts nothing by itself (Plain never passes `autoplay`), and the embed proof fails
    /// a link whose player reports playing before the first tap. A screen may set it for a look
    /// at the other behavior (the TikTok variants driver).
    public var holdsMediaForTap: Bool
    #if DEBUG
    /// The probe's world and handler (`probe`), Debug diagnostics only.
    public static let probeWorldName = "PlainEmbedProbe"
    public static let probeHandlerName = "plainEmbedProbe"
    #endif

    /// The host page for `link`. Every recognized platform has one.
    public init(_ link: SocialLink) {
        self.link = link
        switch link.platform {
        case .instagram:
            let segment = link.shape == .reel ? "reel" : "p"
            embedURL = URL(string: "https://www.instagram.com/\(segment)/\(link.id)/embed/captioned/")!
            embedOrigin = "https://www.instagram.com"
            // Header, a square picture and a caption block, until `MEASURE` says.
            aspectRatio = 0.62
            measuresItself = true
            fillsFrame = false
            holdsMediaForTap = true
        case .tiktok:
            embedURL = URL(string: "https://www.tiktok.com/player/v1/\(link.id)")!
            embedOrigin = "https://www.tiktok.com"
            aspectRatio = 9.0 / 16.0
            measuresItself = false
            fillsFrame = true
            holdsMediaForTap = false
        case .youtube:
            // `playsinline`: else iOS plays it full screen. `enablejsapi` + `origin`: the IFrame
            // API's messages (state, error 153) come to this page and only this page.
            // The privacy-enhanced host: no personalized ads, and the view stays out of a
            // YouTube history (support.google.com/youtube/answer/171780). The embed's store is
            // not persistent either way (`WebViewPool.embedWebView`).
            embedURL = URL(string: "https://www.youtube-nocookie.com/embed/\(link.id)?playsinline=1&enablejsapi=1&origin=https%3A%2F%2Fplainbrowser.com")!
            embedOrigin = "https://www.youtube-nocookie.com"
            aspectRatio = link.shape == .short ? 9.0 / 16.0 : 16.0 / 9.0
            measuresItself = false
            fillsFrame = true
            holdsMediaForTap = true
        case .x:
            // The frame `widgets.js` itself makes for a post, loaded directly: no script of X's
            // runs in Plain's page. `dnt`: X's own "do not use this view to tailor ads".
            embedURL = URL(string: "https://platform.twitter.com/embed/Tweet.html?id=\(link.id)&dnt=true")!
            embedOrigin = "https://platform.twitter.com"
            // A post with a picture, until its resize message says.
            aspectRatio = 0.8
            measuresItself = true
            fillsFrame = false
            holdsMediaForTap = true
        case .reddit:
            // Reddit's embed (`widgets.js` makes the same frame): the post with its media, and
            // its height in a `resize.embed` message. It needs the community (`scope`).
            let community = link.scope ?? ""
            embedURL = URL(string: "https://embed.reddit.com/r/\(community)/comments/\(link.id)/?embed=true&showmedia=true")!
            embedOrigin = "https://embed.reddit.com"
            aspectRatio = 0.8
            measuresItself = true
            fillsFrame = false
            holdsMediaForTap = true
        case .facebook:
            // Facebook's video embed: a public video or reel plays signed out. It says no height
            // of its own worth taking (its resize message is the size it was asked for). A reel
            // fills the frame as a player does; a landscape video keeps 16:9 at full width, since
            // stretched its player letterboxes in black (live runs, 2026-12-08).
            let href = link.canonicalURL.absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
            embedURL = URL(string: "https://www.facebook.com/plugins/video.php?href=\(href)&show_text=false")!
            embedOrigin = "https://www.facebook.com"
            aspectRatio = link.shape == .reel ? 9.0 / 16.0 : 16.0 / 9.0
            measuresItself = false
            fillsFrame = link.shape == .reel
            holdsMediaForTap = true
        case .threads:
            // The frame Threads' `embed.js` makes: the post, and its height as a bare number.
            embedURL = URL(string: "https://www.threads.com/@\(link.handle ?? "")/post/\(link.id)/embed/")!
            embedOrigin = "https://www.threads.com"
            aspectRatio = 0.8
            measuresItself = true
            fillsFrame = false
            holdsMediaForTap = true
        case .spotify:
            // Spotify's embed player: the same preview its page plays to a signed-out visitor,
            // without the sign-in card over it.
            embedURL = URL(string: "https://open.spotify.com/embed/\(link.scope ?? "track")/\(link.id)")!
            embedOrigin = "https://open.spotify.com"
            aspectRatio = 1
            measuresItself = false
            fillsFrame = true
            holdsMediaForTap = true
        }
        #if DEBUG
        if let origin = PostViewTestSite.origin {
            embedURL = URL(string: "\(origin)/embed/\(link.platform.rawValue)/\(link.id)")!
            embedOrigin = origin
        }
        #endif
    }

    /// The iframe's address: X's, Reddit's and Threads' embeds take their light or dark look
    /// from the address.
    public func source(dark: Bool) -> String {
        #if DEBUG
        if PostViewTestSite.origin != nil { return embedURL.absoluteString }
        #endif
        switch link.platform {
        case .x: return embedURL.absoluteString + "&theme=\(dark ? "dark" : "light")"
        case .reddit: return dark ? embedURL.absoluteString + "&theme=dark" : embedURL.absoluteString
        case .threads: return dark ? embedURL.absoluteString + "?theme=dark" : embedURL.absoluteString
        default: return embedURL.absoluteString
        }
    }

    /// The page's HTML. `dark`: the black ground for video, else paper. `framed` (the post
    /// frame): the ground is the frame's own, seen through the page, and an embed that does not
    /// size itself (a player) fills the page instead of keeping its ratio at full width, so the
    /// whole player and its controls are on screen without a scroll (`fillsFrame`).
    public func html(dark: Bool, framed: Bool = false) -> String {
        let ground = framed ? "transparent" : dark ? "#000000" : "#FFF6E6"
        let ratio = String(format: "%.4f", aspectRatio)
        // A player that keeps its shape in the frame fits both ways: full width, or as tall as
        // the frame (a short landscape stage) with its controls on screen, centered.
        let size = framed && fillsFrame ? "height:100vh;"
            : framed && !measuresItself ? "aspect-ratio:\(ratio);width:min(100vw,calc(100vh * \(ratio)));margin:0 auto;"
            : "aspect-ratio:\(ratio);"
        // The iframe may use autoplay (after the user's tap), encrypted media, picture in picture
        // and full screen; never the camera, microphone or location.
        return """
        <!doctype html>
        <html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
        <meta name="referrer" content="strict-origin-when-cross-origin">
        <style>
        html,body{margin:0;padding:0;background:\(ground);}
        #embed{display:block;border:0;width:100%;\(size)}
        </style></head>
        <body><iframe id="embed" src="\(Self.escapeHTML(source(dark: dark)))" \
        allow="autoplay; encrypted-media; picture-in-picture; fullscreen" allowfullscreen \
        referrerpolicy="strict-origin-when-cross-origin" title="\(Self.escapeHTML(link.platform.displayName))"></iframe></body></html>
        """
    }

    /// The bridge, run at document end in `worldName`: reports the iframe's own load, and passes
    /// on only the embed origin's known messages, already checked and clamped. For YouTube it
    /// sends the IFrame API's `listening` handshake (the documented way its player starts
    /// posting state); it never presses play or touches the embed.
    public func bridge() -> String {
        let origin = Self.jsString(embedOrigin)
        let platform = Self.jsString(link.platform.rawValue)
        return """
        (() => {
          const origin = \(origin), platform = \(platform);
          const frame = document.getElementById("embed");
          if (!frame) return;
          const send = (m) => { try { window.webkit.messageHandlers.\(Self.handlerName).postMessage(m); } catch (e) {} };
          let heard = false, lastClock = -1000;
          frame.addEventListener("load", () => {
            send({kind: "frameLoad", ms: performance.now()});
            if (platform !== "youtube") return;
            let tries = 0;
            const listen = () => {
              if (heard || tries++ > 20 || !frame.contentWindow) return;
              frame.contentWindow.postMessage(JSON.stringify({event: "listening", id: 1, channel: "widget"}), origin);
              setTimeout(listen, 250);
            };
            listen();
          });
          window.addEventListener("message", (event) => {
            if (event.origin !== origin) return;
            let data = event.data;
            if (typeof data === "string") {
              if (data.length > 20000) return;
              try { data = JSON.parse(data); } catch (e) { return; }
            }
            const clampHeight = (h) => Math.min(4000, Math.max(200, h));
            if (platform === "threads" && typeof data === "number" && isFinite(data)) {
              // Threads' embed tells its height as a bare number (its `embed.js` sets it as is).
              const height = clampHeight(data);
              frame.style.aspectRatio = "auto";
              frame.style.height = height + "px";
              send({kind: "measure", height: height, ms: performance.now()});
              return;
            }
            if (!data || typeof data !== "object") return;
            heard = true;
            if (platform === "reddit" && data.type === "resize.embed" && typeof data.data === "number" && isFinite(data.data)) {
              // Reddit's embed tells its height as `widgets.js` would hear it.
              const height = clampHeight(data.data);
              frame.style.aspectRatio = "auto";
              frame.style.height = height + "px";
              send({kind: "measure", height: height, ms: performance.now()});
            } else if (platform === "instagram" && data.type === "MEASURE" && data.details && typeof data.details.height === "number") {
              const height = clampHeight(data.details.height);
              frame.style.aspectRatio = "auto";
              frame.style.height = height + "px";
              send({kind: "measure", height: height, ms: performance.now()});
            } else if (platform === "x" && data["twttr.embed"] && typeof data["twttr.embed"] === "object"
                && data["twttr.embed"].method === "twttr.private.resize" && Array.isArray(data["twttr.embed"].params)
                && data["twttr.embed"].params[0] && typeof data["twttr.embed"].params[0].height === "number") {
              // X's embed tells its height as `widgets.js` would hear it.
              const height = clampHeight(data["twttr.embed"].params[0].height);
              frame.style.aspectRatio = "auto";
              frame.style.height = height + "px";
              send({kind: "measure", height: height, ms: performance.now()});
            } else if (platform === "tiktok" && data["x-tiktok-player"] === true && typeof data.type === "string") {
              // TikTok's embed player messages (developers.tiktok.com/doc/embed-player): ready,
              // state, error, and what tells a video that runs without sound (mute, volume) or
              // does not run at all (its clock, at most one message a second).
              const number = (v) => typeof v === "number" && isFinite(v) ? v : null;
              const now = performance.now();
              if (["onPlayerReady", "onStateChange", "onError"].includes(data.type)) {
                send({kind: "tiktok", type: data.type, value: number(data.value), ms: now});
              } else if (data.type === "onMute") {
                send({kind: "tiktok", type: "onMute", value: data.value ? 1 : 0, ms: now});
              } else if (data.type === "onVolumeChange") {
                send({kind: "tiktok", type: "onVolumeChange", value: number(data.value), ms: now});
              } else if (data.type === "onPlayerError" && data.value && typeof data.value === "object") {
                send({kind: "tiktok", type: "onPlayerError", value: number(data.value.errorCode), ms: now});
              } else if (data.type === "onCurrentTime" && data.value && typeof data.value === "object" && now - lastClock >= 1000) {
                lastClock = now;
                const at = number(data.value.currentTime);
                send({kind: "tiktok", type: "onCurrentTime", value: at === null ? null : Math.round(at * 1000), ms: now});
              }
            } else if (platform === "youtube" && typeof data.event === "string") {
              if (data.event === "onReady") send({kind: "youtube", type: "onReady", value: null, ms: performance.now()});
              else if ((data.event === "onStateChange" || data.event === "onError") && typeof data.info === "number")
                send({kind: "youtube", type: data.event, value: data.info, ms: performance.now()});
              else if (data.event === "infoDelivery" && data.info && typeof data.info.playerState === "number")
                send({kind: "youtube", type: "onStateChange", value: data.info.playerState, ms: performance.now()});
            }
          });
        })();
        """
    }

    #if DEBUG
    /// A listener for a look at what an embed does (Debug diagnostics, off unless a proof asks:
    /// `-PlainProofEmbedDiagnostics`; never part of a pass). It runs in every frame, in a content
    /// world of its own, and only listens: it shares the page's document but none of its script,
    /// calls nothing in it and changes nothing, so the embed behaves as without it. It reports
    /// each media element's own events with the element's state (muted, volume, ready state,
    /// clock, decoded audio), errors and refused loads, the first touches, and a census of the
    /// frame's media every two seconds for a minute.
    public static func probe() -> String {
        """
        (() => {
          const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.\(probeHandlerName);
          // The blank frames a player makes for its own use tell nothing.
          if (!handler || location.protocol === "about:") return;
          let sent = 0;
          const send = (text) => { if (sent++ < 120) { try { handler.postMessage(String(text).slice(0, 400)); } catch (e) {} } };
          const top = window === window.top;
          const where = (top ? "host" : "frame") + " " + location.origin + location.pathname.slice(0, 40);
          const short = (n) => typeof n === "number" && isFinite(n) ? Math.round(n * 100) / 100 : "-";
          const media = (m) => {
            const kind = (m.currentSrc || "").startsWith("blob:") ? "blob" : ((m.currentSrc || "").split("?")[0].split(".").pop() || "-").slice(0, 8);
            return m.tagName.toLowerCase() + " muted=" + m.muted + " vol=" + short(m.volume) + " paused=" + m.paused
              + " ready=" + m.readyState + " t=" + short(m.currentTime) + "/" + short(m.duration)
              + " audioBytes=" + (typeof m.webkitAudioDecodedByteCount === "number" ? m.webkitAudioDecodedByteCount : "-")
              + " size=" + (m.videoWidth || 0) + "x" + (m.videoHeight || 0) + " inline=" + (m.playsInline === true) + " src=" + kind;
          };
          send(where + " | start t=" + Math.round(performance.now()) + " VideoDecoder=" + (typeof VideoDecoder) + " AudioContext=" + (typeof AudioContext)
            + " ManagedMediaSource=" + (typeof ManagedMediaSource) + " visible=" + document.visibilityState + " ua=" + navigator.userAgent.slice(-60));
          for (const name of ["loadstart", "loadedmetadata", "loadeddata", "canplay", "play", "playing", "pause", "waiting", "stalled", "ended", "volumechange", "error", "emptied"]) {
            document.addEventListener(name, (event) => {
              const target = event.target;
              if (!target || !("readyState" in target) || !("muted" in target)) return;
              const error = name === "error" && target.error ? " code=" + target.error.code : "";
              send(where + " | " + Math.round(performance.now()) + " " + name + error + " " + media(target));
            }, true);
          }
          window.addEventListener("error", (event) => {
            const target = event.target;
            if (target && target !== window && target.tagName) {
              const from = (target.src || target.href || "").split("?")[0].slice(0, 120);
              send(where + " | " + Math.round(performance.now()) + " load failed " + target.tagName.toLowerCase() + " " + from);
            } else {
              send(where + " | " + Math.round(performance.now()) + " script error " + String(event.message || "").slice(0, 160));
            }
          }, true);
          window.addEventListener("unhandledrejection", (event) => {
            const reason = event.reason;
            send(where + " | " + Math.round(performance.now()) + " rejected " + String(reason && (reason.name || "") + " " + (reason.message || reason)).slice(0, 200));
          });
          document.addEventListener("securitypolicyviolation", (event) => {
            send(where + " | " + Math.round(performance.now()) + " csp " + event.violatedDirective + " " + String(event.blockedURI).slice(0, 120));
          });
          let touches = 0, census = 0;
          const count = () => {
            const all = Array.from(document.querySelectorAll("video,audio"));
            send(where + " | " + Math.round(performance.now()) + " census media=" + all.length + " canvas=" + document.querySelectorAll("canvas").length
              + " requests=" + performance.getEntriesByType("resource").length + " active=" + (navigator.userActivation ? navigator.userActivation.isActive : "-")
              + all.slice(0, 3).map((m) => " [" + media(m) + "]").join(""));
            if (++census < 30) setTimeout(count, 2000);
          };
          document.addEventListener("pointerdown", (event) => {
            if (touches++ < 4) send(where + " | " + Math.round(performance.now()) + " touch trusted=" + event.isTrusted);
          }, true);
          if (!top) setTimeout(count, 1000);
        })();
        """
    }
    #endif

    static func escapeHTML(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for character in text {
            switch character {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&#39;"
            default: out.append(character)
            }
        }
        return out
    }

    /// A JavaScript string literal for `text` (JSON's escaping, plus `<` so it never closes a tag).
    static func jsString(_ text: String) -> String {
        let data = (try? JSONEncoder().encode(text)) ?? Data("\"\"".utf8)
        return String(decoding: data, as: UTF8.self).replacingOccurrences(of: "<", with: "\\u003C")
    }
}

/// A message from the host page's bridge, checked again on the Swift side: anything else is
/// dropped (docs/research/messages.md §6, "Messages are untrusted").
public enum EmbedMessage: Equatable, Sendable {
    /// The iframe finished loading, `ms` after the host page started.
    case frameLoad(ms: Double)
    /// Instagram's `MEASURE` or X's resize: the embed's height, clamped to 200...4000.
    case measure(height: Double, ms: Double)
    /// A player's state or error (TikTok, YouTube). YouTube states: -1 unstarted, 0 ended,
    /// 1 playing, 2 paused, 3 buffering, 5 cued; TikTok: -1 init, 0 ended, 1 playing, 2 paused,
    /// 3 buffering. YouTube error 153: the embed got no Referer. TikTok also tells `mute` (1
    /// muted, 0 not), `volume` (0 to 100), `clock` (the video's time in ms, at most once a
    /// second) and `playerError` (its code: 1001 invalid video, 1002 embedding off, 2001 server,
    /// 2005 too many requests, 3001 playback, 3002 autoplay).
    case player(platform: SocialLink.Platform, event: PlayerEvent, value: Int?, ms: Double)

    public enum PlayerEvent: String, Sendable {
        case ready, stateChange, error, mute, volume, clock, playerError
    }

    public static let heightRange: ClosedRange<Double> = 200...4000

    /// The message for a body the handler received, or nil when it is not one of the known shapes.
    public static func parse(_ body: Any) -> EmbedMessage? {
        guard let dict = body as? [String: Any], let kind = dict["kind"] as? String else { return nil }
        let ms = (dict["ms"] as? NSNumber)?.doubleValue ?? 0
        guard ms.isFinite, ms >= 0 else { return nil }
        switch kind {
        case "frameLoad":
            return .frameLoad(ms: ms)
        case "measure":
            guard let height = (dict["height"] as? NSNumber)?.doubleValue, height.isFinite else { return nil }
            return .measure(height: min(max(height, heightRange.lowerBound), heightRange.upperBound), ms: ms)
        case "tiktok", "youtube":
            guard let type = dict["type"] as? String else { return nil }
            let event: PlayerEvent
            switch type {
            case "onPlayerReady", "onReady": event = .ready
            case "onStateChange": event = .stateChange
            case "onError": event = .error
            case "onMute" where kind == "tiktok": event = .mute
            case "onVolumeChange" where kind == "tiktok": event = .volume
            case "onCurrentTime" where kind == "tiktok": event = .clock
            case "onPlayerError" where kind == "tiktok": event = .playerError
            default: return nil
            }
            // A number that fits (a wild one from the page would trap in `intValue`'s caller).
            let value = (dict["value"] as? NSNumber).map(\.doubleValue).flatMap { $0.isFinite && abs($0) < 1e9 ? Int($0) : nil }
            return .player(platform: kind == "tiktok" ? .tiktok : .youtube, event: event, value: value, ms: ms)
        default:
            return nil
        }
    }
}
