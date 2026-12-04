#if DEBUG
import Foundation

/// Plain's local host page around an official embed (docs/research/messages.md §6, "Rules for the
/// post frame"): a fixed template per platform, loaded with base URL `https://plainbrowser.com/`
/// so the embed sees Plain's page as its parent (YouTube needs that Referer; TikTok refuses a
/// direct load). The page makes no request of its own; the embed is never restyled, hidden or
/// scripted. Its one script (`bridge`) runs in its own content world and only listens.
/// Debug only until Messages is built (Messages phase 0 proofs).
public struct EmbedHostPage: Sendable {
    /// The base URL the host page loads under.
    public static let baseURL = URL(string: "https://plainbrowser.com/")!
    /// The content world and message handler the bridge talks through.
    public static let worldName = "PlainEmbed"
    public static let handlerName = "plainEmbed"

    public let link: SocialLink
    /// The embed's own address (the iframe's `src`).
    public let embedURL: URL
    /// The only origin whose messages the bridge accepts.
    public let embedOrigin: String
    /// Width over height when no height message arrives (the fixed aspect ratio fallback).
    public let aspectRatio: Double
    /// Whether the embed sizes itself by message (Instagram's `MEASURE`).
    public let measuresItself: Bool

    /// The host page for `link`, or nil for a platform without an embed in the proofs (X).
    public init?(_ link: SocialLink) {
        self.link = link
        switch link.platform {
        case .instagram:
            let segment = link.shape == .reel ? "reel" : "p"
            embedURL = URL(string: "https://www.instagram.com/\(segment)/\(link.id)/embed/captioned/")!
            embedOrigin = "https://www.instagram.com"
            // Header, a square picture and a caption block, until `MEASURE` says.
            aspectRatio = 0.62
            measuresItself = true
        case .tiktok:
            embedURL = URL(string: "https://www.tiktok.com/player/v1/\(link.id)")!
            embedOrigin = "https://www.tiktok.com"
            aspectRatio = 9.0 / 16.0
            measuresItself = false
        case .youtube:
            // `playsinline`: else iOS plays it full screen. `enablejsapi` + `origin`: the IFrame
            // API's messages (state, error 153) come to this page and only this page.
            embedURL = URL(string: "https://www.youtube.com/embed/\(link.id)?playsinline=1&enablejsapi=1&origin=https%3A%2F%2Fplainbrowser.com")!
            embedOrigin = "https://www.youtube.com"
            aspectRatio = link.shape == .short ? 9.0 / 16.0 : 16.0 / 9.0
            measuresItself = false
        case .x:
            return nil
        }
    }

    /// The page's HTML. `dark`: the black ground for video, else paper.
    public func html(dark: Bool) -> String {
        let ground = dark ? "#000000" : "#FFF6E6"
        // The iframe may use autoplay (after the user's tap), encrypted media, picture in picture
        // and full screen; never the camera, microphone or location.
        return """
        <!doctype html>
        <html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
        <meta name="referrer" content="strict-origin-when-cross-origin">
        <style>
        html,body{margin:0;padding:0;background:\(ground);}
        #embed{display:block;border:0;width:100%;aspect-ratio:\(String(format: "%.4f", aspectRatio));}
        </style></head>
        <body><iframe id="embed" src="\(Self.escapeHTML(embedURL.absoluteString))" \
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
          let heard = false;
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
            if (!data || typeof data !== "object") return;
            heard = true;
            const clampHeight = (h) => Math.min(4000, Math.max(200, h));
            if (platform === "instagram" && data.type === "MEASURE" && data.details && typeof data.details.height === "number") {
              const height = clampHeight(data.details.height);
              frame.style.aspectRatio = "auto";
              frame.style.height = height + "px";
              send({kind: "measure", height: height, ms: performance.now()});
            } else if (platform === "tiktok" && data["x-tiktok-player"] === true && typeof data.type === "string") {
              const value = typeof data.value === "number" ? data.value : null;
              if (["onPlayerReady", "onStateChange", "onError"].includes(data.type)) {
                send({kind: "tiktok", type: data.type, value: value, ms: performance.now()});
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
    /// Instagram's `MEASURE`: the embed's height, clamped to 200...4000.
    case measure(height: Double, ms: Double)
    /// A player's state or error (TikTok, YouTube). YouTube states: -1 unstarted, 0 ended,
    /// 1 playing, 2 paused, 3 buffering, 5 cued; TikTok: -1 init, 0 ended, 1 playing, 2 paused,
    /// 3 buffering. YouTube error 153: the embed got no Referer.
    case player(platform: SocialLink.Platform, event: PlayerEvent, value: Int?, ms: Double)

    public enum PlayerEvent: String, Sendable {
        case ready, stateChange, error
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
            default: return nil
            }
            let value = (dict["value"] as? NSNumber).map { $0.intValue }
            return .player(platform: kind == "tiktok" ? .tiktok : .youtube, event: event, value: value, ms: ms)
        default:
            return nil
        }
    }
}
#endif
