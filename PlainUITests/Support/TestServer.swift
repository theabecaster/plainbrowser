import Foundation
import Network
import UIKit

/// A tiny HTTP server on localhost for the UI tests, so they never depend on the network.
/// The simulator shares the Mac's loopback, so the app reaches it at `localhost:<port>`.
///
/// Pages:
/// - `/a`: "Page A", with a link to `/b`.
/// - `/b`: "Page B".
/// - `/count`: "Load N", where N counts this page's loads (pull to refresh reloads it).
/// - `/fresh`: "Fresh N" and the request's cache headers ("Cache no-cache" for a reload from the
///   origin), N counting its loads (the pill's Reload and Reload Without Cache).
/// - `/long`: a long article, for scrolling and the toolbar collapse.
/// - `/long-viewport`: the long article with a line that says the lowest and highest layout
///   viewport height the page's resize events saw, and how many there were ("Viewport heights 659
///   to 659, resizes 0"), for the bar's motion.
/// - `/footer`: a long page with a `position: fixed` footer, for the page's bottom inset.
/// - `/fixed-header`, `/sticky-header`, `/dark-header`: long pages with a fixed, a sticky, and a
///   dark page's fixed black header, for the top bar's inset on the Duo's inner screen. A
///   `headerBox` image spans each header, for its frame.
/// - `/app-bar`: a long page whose fixed app bar hides as it scrolls down and shows as it scrolls up.
/// - `/ua`: "Desktop UA" or "Mobile UA", from the request's user agent (Desktop Site).
/// - `/blocking`: "Ad blocked" or "Ad loaded", whether `/jquery.overlayad.js` (an EasyList rule
///   that matches any site) was blocked.
/// - `/trackers`: "Tracker blocked" or "Tracker loaded", whether Google Tag Manager's script (a
///   tracker the Privacy Report counts) was blocked.
/// - `/article`: a readerable article (Reader), with a link to `/b`.
/// - `/location`: asks for the location (a permission prompt).
/// - `/framed-location`: an iframe (`/location-frame`) whose Find Me button asks for the location.
/// - `/camera`: asks for the camera and microphone as it loads (a video call's first page).
/// - `/photo`: a picture (`/sunset.svg`) to long-press for Save Image.
/// - `/framed-photo`: the same linked picture inside an iframe (`/photo-frame`).
/// - `/picture`: a picture that is no link (the image menu's own Open and Share).
/// - `/details`: a phone number, an address, a date, a flight and an order number in text.
/// - `/special`: links to a calendar file, a contact card, a 3D model and a two-event calendar.
/// - `/echo?...`: shows its query as the server got it (link tracking parameters).
/// - `/photo-decoy`: a linked picture whose page dispatches a press of its own after each real
///   one, to hide the image items if dispatched presses counted.
/// - `/login`: a sign-in form with the `autocomplete` hints AutoFill reads.
/// - `/passkey`: "Sign In with a Passkey", which asks for a passkey; the heading says how it ended.
/// - `/french`: a page in French (`lang="fr"`) whose sentences the app's test translator knows.
/// - `/french-article`: a readerable article in French (Show Reader and Translate Page both apply).
/// - `/consent`: a shop page with a OneTrust cookie banner; the heading says how it was answered.
/// - `/paint-start`, `/paint-target`: the perf gate's link tap to first paint. The start page notes
///   when its link is tapped; the target shows "Paint <ms> fcp", from that tap to its own first
///   contentful paint (Paint Timing), both on the page's clock.
/// - `/audio`: a looping audio track with Play Audio; its heading says "Audio playing".
///   `/audio-tail` plays until the page leaves the screen, then the clip's last four seconds
///   ("Audio ended").
/// - `/video`, `/video-bare`, `/custom-player`, `/autoplay`: media pages (`mediaPage`) with
///   `/media-clip.mp4`: a video with controls and `playsinline`; one with neither (iPhone plays
///   it in the native player); a site's own player box that asks for fullscreen the way YouTube's
///   does; a muted video that autoplays inline. Their heading says what happened.
/// - `/site-player`: a site that serves its desktop player to a desktop user agent and its mobile
///   player otherwise, as YouTube, Vimeo and X do. The desktop player fullscreens its box when the
///   page may and otherwise says "Your browser doesn't support full screen" (the owner saw this on
///   the Duo's inner screen with the desktop site); the mobile one opens the video's own
///   fullscreen, the native player. `site` says which player it is.
/// - `/to-app`, `/hop-app`, `/hop-b`: redirects (302), for links that end in an app: to a
///   link the simulator's Shortcuts claims (`TestServer.appLink`), to `/to-app` (a two-hop
///   chain), and to `/b` (a tracker that ends on a plain page).
/// - `/frameless-link?<address>` and its kin (`-focus`, `-short`, `-inner`, `-endless`, `-menu`): pages of FramelessTests
///   with one link to that address; `/frameless-hop?<address>` gets to the short one, on the other site, by two redirects.
/// - `/schemes`: links to other apps' schemes (`spotify:`, `shortcuts:`, `mailto:`), and buttons
///   whose script clicks one a moment later with no touch (AppLinkTests).
/// - `/carrier/<carrier host>/<path>`: "Carrier Tracking", a carrier's page at that address for the
///   pill's package glyph (`-PlainPackagePagesTestSite`, PillPackageTests).
/// - `/post-links`, `/post/<host>/<path>`, `/embed/<platform>/<id>`: Post View's stand-ins for
///   the platforms (`-PlainPostViewTestSite`): a page linking to the posts, a post's own page and
///   its embed (`ABC123` shows, `GONE99` never measures, `LONG123` runs past the screen,
///   `SHORT123` ends on it, `WAIT123` and the video `7000000000000000000` wait as `/held` does; an
///   X post is dark, a TikTok one is a player that fills its frame).
/// - `/held`: a page whose answer waits until the test calls `releaseHeld()` (at most
///   `heldLimit`): it stays loading for as long as the test needs, however slow the steps before.
/// - `/held-style`: a page that commits at once and can't paint until its style sheet comes, which
///   waits as `/held` does; `/held-link`: a page with a link to `/held`, and one that opens an
///   empty window and writes a page into it; `/held-dropped`: no answer at all until
///   `stopDroppingHeld()`, then `/held`; `/held-later`: answers once, then `/held`.
/// - `/downloads`: links to every kind of download (`serveDownload`): an attachment, files WebKit
///   can't show (zip, dmg, pkg), a PDF shown and one as an attachment, an `<a download>` link, a
///   `blob:` and a `data:` link made by the page's script, a large slow file, one that fails half
///   way the first time, and one slow enough to cancel or leave the app during.
/// - `/wallet`: "Add to Apple Wallet" links (WalletPassTests): a pass, a bundle of two, a pass
///   in a new tab (`target=_blank`), and a pass Wallet can't read (`WalletTestPasses`).
/// - `/keep?set=1`, `/keep`: a site's five kinds of data (a session cookie with no expiry, as
///   most sign-ins use; a persistent cookie; localStorage; sessionStorage; an IndexedDB record).
///   `?set=1` stores all five and replaces itself with `/keep`, which says which are still there:
///   "Kept 5 of 5", and a line per kind ("Session cookie kept" or "Session cookie lost").
/// - `/place/<kind>`: measures the reader's place through a change of size (`PlacePage`, `places`).
/// - `/big`: a large light-only page (3,000 paragraphs, 4,000 style rules, 300 background
///   pictures; the same as WebEngineTests' `DarkPagesTests.bigPage`), for the heavy scroll test.
final class TestServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "TestServer")
    private var loads = 0
    /// Requests for `/long?reload=slow` so far: the first answers at once, later ones slowly.
    private var slowReloads = 0
    /// Requests for `/launch-slow` so far: the first answers at once, later ones after 5 s (a
    /// relaunch over a slow network, fix-relaunch-white).
    private var slowLaunches = 0
    private var freshLoads = 0
    private var heavyLoads: [Int: Int] = [:]
    /// Answers to `/held` requests not sent yet (`releaseHeld`).
    private var held: [Int: @Sendable () -> Void] = [:]
    private var heldCount = 0
    private var dropsHeld = true
    private var answersNextHeld = true
    /// The longest a `/held` answer waits, so a test that never releases it leaves no connection open.
    private static let heldLimit: Double = 600
    private var freshPictureLoads = 0
    /// What `/place/<kind>` pages reported, in order (JSON), read by `places`.
    private var placeNotes: [String] = []
    /// The last request's `Cache-Control` and `Pragma` values, for `/fresh`.
    private var cacheHeaders = ""
    private(set) var port: UInt16 = 0

    init() throws {
        listener = try NWListener(using: .tcp, on: .any)
    }

    /// Starts listening and returns once the port is known.
    func start() throws {
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { [weak self] state in
            if case .ready = state {
                self?.port = self?.listener.port?.rawValue ?? 0
                ready.signal()
            }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success, port != 0 else {
            throw URLError(.cannotConnectToHost)
        }
    }

    func stop() {
        listener.cancel()
    }

    /// What `/place/<kind>` pages have reported so far (JSON, `PlacePage`).
    var places: [String] { queue.sync { placeNotes } }

    /// The address as typed into the address bar.
    func address(_ path: String) -> String {
        "localhost:\(port)\(path)"
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, _, _ in
            guard let self, let data, let request = String(data: data, encoding: .utf8) else {
                connection.cancel()
                return
            }
            let path = request.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            if path.hasPrefix("/media-clip.mp4") {
                self.serveClip(connection, request: request)
                return
            }
            if path.hasPrefix("/dl/") {
                self.serveDownload(connection, path: path)
                return
            }
            // Another site that sends on to one of its pages, in two hops.
            let hop = path.hasPrefix("/frameless-hop?") ? "/frameless-hop-on?" + path.dropFirst(15)
                : path.hasPrefix("/frameless-hop-on?") ? "http://127.0.0.1:\(self.port)/frameless-short?" + path.dropFirst(18) : nil
            if let location = hop ?? Self.redirects[path] {
                let header = "HTTP/1.1 302 Found\r\nLocation: \(location)\r\nContent-Length: 0\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in connection.cancel() })
                return
            }
            let agent = request.split(separator: "\r\n")
                .first { $0.lowercased().hasPrefix("user-agent:") }.map(String.init) ?? ""
            self.cacheHeaders = request.split(separator: "\r\n")
                .filter { $0.lowercased().hasPrefix("cache-control:") || $0.lowercased().hasPrefix("pragma:") }
                .compactMap { $0.split(separator: ":", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces) }
                .joined(separator: " ")
            let (status, body) = self.page(for: path, userAgent: agent)
            let isFile = path.hasPrefix("/file.txt")
            let type = path.hasSuffix(".js") ? "application/javascript"
                : path.hasSuffix(".svg") ? "image/svg+xml" : (isFile ? "text/plain" : "text/html; charset=utf-8")
            // A download: the browser saves it instead of showing it.
            let disposition = isFile ? "Content-Disposition: attachment; filename=\"plain-notes.txt\"\r\n" : ""
            let header = """
            HTTP/1.1 \(status)\r
            Content-Type: \(type)\r
            \(disposition)\
            Content-Length: \(body.utf8.count)\r
            Cache-Control: \(path == "/fresh.svg" ? "max-age=3600" : "no-store")\r
            Connection: close\r
            \r

            """
            // `/slow` answers after a few seconds: a page that stays loading (Stop, the progress bar).
            // `/long?reload=slow` loads at once and reloads slowly: a pull to refresh keeps spinning.
            var delay: Double = path.hasPrefix("/slow") ? 8 : 0
            // Counted in `page(for:)`, which also gives the late answer its own colour.
            if path.hasPrefix("/launch-slow"), self.slowLaunches > 1 { delay = 5 }
            if path.contains("reload=slow") {
                self.slowReloads += 1
                if self.slowReloads > 1 { delay = 3 }
            }
            let send: @Sendable () -> Void = {
                connection.send(content: Data((header + body).utf8), completion: .contentProcessed { _ in
                    connection.cancel()
                })
            }
            // The page a style sheet holds back comes at once, and its sheet waits.
            if path.hasPrefix("/held") && !path.hasPrefix("/held-style") && !path.hasPrefix("/held-link")
                || path.hasPrefix("/embed/") && (path.contains("WAIT123") || path.contains("7000000000000000000")) {
                if path.hasPrefix("/held-dropped"), self.dropsHeld { return connection.cancel() }
                if path.hasPrefix("/held-later"), self.answersNextHeld {
                    self.answersNextHeld = false
                    return send()
                }
                self.heldCount += 1
                let id = self.heldCount
                self.held[id] = send
                self.queue.asyncAfter(deadline: .now() + Self.heldLimit) { [weak self] in self?.held.removeValue(forKey: id)?() }
                return
            }
            self.queue.asyncAfter(deadline: .now() + delay, execute: send)
        }
    }

    /// `/keep`: stores (with `?set=1`) and reports a site's five kinds of data.
    private static let keepPage = """
        <h1 id="kept">Checking</h1><p id="lines"></p><script>
        function record(write) { return new Promise(done => {
          const open = indexedDB.open('keep', 1);
          open.onupgradeneeded = () => open.result.createObjectStore('kv');
          open.onerror = () => done('');
          open.onsuccess = () => {
            const tx = open.result.transaction('kv', write ? 'readwrite' : 'readonly');
            const store = tx.objectStore('kv');
            if (write) { store.put('1', 'k'); tx.oncomplete = () => done('1'); return; }
            const get = store.get('k');
            get.onsuccess = () => done(get.result || ''); get.onerror = () => done('');
          };
        }); }
        (async () => {
          if (location.search === '?set=1') {
            document.cookie = 'keep_session=1; path=/';
            document.cookie = 'keep_persistent=1; path=/; max-age=86400';
            localStorage.setItem('keep', '1'); sessionStorage.setItem('keep', '1');
            await record(true);
            location.replace('/keep');
            return;
          }
          const kinds = [
            ['Session cookie', document.cookie.includes('keep_session=1')],
            ['Persistent cookie', document.cookie.includes('keep_persistent=1')],
            ['Local storage', localStorage.getItem('keep') === '1'],
            ['Session storage', sessionStorage.getItem('keep') === '1'],
            ['IndexedDB', (await record(false)) === '1'],
          ];
          document.getElementById('lines').innerHTML =
            kinds.map(([name, kept]) => '<div>' + name + (kept ? ' kept' : ' lost') + '</div>').join('');
          document.getElementById('kept').textContent = 'Kept ' + kinds.filter(k => k[1]).length + ' of 5';
        })();
        </script>
        """

    /// A link an app in every simulator claims: Shortcuts takes `www.icloud.com/shortcuts/<id>`
    /// (docs/research/app-links.md, section 3). Not Maps, whose `maps.apple.com/?q=` link works
    /// too: its first launches on a new simulator ask for location and then contacts, and those
    /// system alerts stay over Plain when the test comes back and take its next tap. Shortcuts
    /// opens with a screen of its own and asks the system for nothing. The id names no shortcut.
    static let appLink = "https://www.icloud.com/shortcuts/0123456789abcdef0123456789abcdef"
    private static let redirects = ["/to-app": appLink, "/hop-app": "/to-app", "/hop-b": "/b"]

    /// Sends every `/held` answer waiting `seconds` from now: the load ends while the test is busy
    /// (a press under way).
    /// A request not in yet is sent as it comes (looked for every 50 ms, up to 2 s).
    func releaseHeld(after seconds: Double) {
        queue.asyncAfter(deadline: .now() + seconds) { [weak self] in self?.sendHeldWhenIn(tries: 40) }
    }

    private func sendHeldWhenIn(tries: Int) {
        guard held.isEmpty else {
            let waiting = held.values
            held = [:]
            waiting.forEach { $0() }
            return
        }
        guard tries > 0 else { return }
        queue.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.sendHeldWhenIn(tries: tries - 1) }
    }

    /// `/held-dropped` waits like `/held` from here on.
    func stopDroppingHeld() { queue.sync { dropsHeld = false } }

    /// Sends every `/held` answer waiting so far.
    func releaseHeld() {
        queue.sync {
            let waiting = held.values
            held = [:]
            waiting.forEach { $0() }
        }
    }

    /// The test clip (`media-clip.mp4`: 60 s, 256x144 H.264 with a quiet AAC tone, so a playing
    /// page is audible as a real video is). WebKit's media loader asks for byte ranges and plays
    /// nothing from a server that ignores them, so this answers `Range` with 206.
    private static let clip: Data = {
        let url = Bundle(for: TestServer.self).url(forResource: "media-clip", withExtension: "mp4")
        return url.flatMap { try? Data(contentsOf: $0) } ?? Data()
    }()

    private func serveClip(_ connection: NWConnection, request: String) {
        let clip = Self.clip
        var range = 0..<clip.count
        var status = "200 OK"
        // One range: `a-b`, `a-` or the last N bytes (`-N`). Several ranges get the whole file (200).
        if let line = request.split(separator: "\r\n").first(where: { $0.lowercased().hasPrefix("range: bytes=") }),
           !line.contains(",") {
            let spec = line.dropFirst("range: bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
            if spec.count == 2 {
                let last = clip.count - 1
                let (start, end): (Int?, Int?) = spec[0].isEmpty
                    ? (Int(spec[1]).map { max(0, clip.count - $0) }, last)
                    : (Int(spec[0]), spec[1].isEmpty ? last : Int(spec[1]).map { min($0, last) })
                if let start, let end, start <= end {
                    range = start..<(end + 1)
                    status = "206 Partial Content"
                }
            }
        }
        let contentRange = status.hasPrefix("206")
            ? "Content-Range: bytes \(range.lowerBound)-\(range.upperBound - 1)/\(clip.count)\r\n" : ""
        let header = "HTTP/1.1 \(status)\r\nContent-Type: video/mp4\r\nAccept-Ranges: bytes\r\n\(contentRange)"
            + "Content-Length: \(range.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(header.utf8) + clip.subdata(in: range), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    /// Requests for `/dl/flaky.zip` so far: the first stops half way, later ones finish.
    private var flakyLoads = 0

    /// A minimal one-page PDF.
    private static let pdf: Data = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 300, height: 300)).pdfData { context in
        context.beginPage()
        ("A PDF from the Plain test server" as NSString).draw(at: CGPoint(x: 20, y: 20), withAttributes: nil)
    }

    /// `/dl/...`: the downloads page's files. Bodies go in chunks with pauses, so a large file
    /// shows progress for a while; `flaky.zip` closes its first answer half way.
    private func serveDownload(_ connection: NWConnection, path: String) {
        let name = String(path.dropFirst("/dl/".count).split(separator: "?").first ?? "")
        let query = path.split(separator: "?", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
        var type = "application/octet-stream"
        var disposition = ""
        var body = Data("Plain test file \(name)\n".utf8)
        var chunks = 1
        var pause = 0.0
        var stopAfter: Int?
        switch name {
        case "attachment.txt":
            type = "text/plain"
            disposition = "attachment; filename=\"plain-attachment.txt\""
        case "page.txt":
            type = "text/plain"
        case "archive.zip": type = "application/zip"
        case "ticket.pkpass":
            type = "application/vnd.apple.pkpass"
            body = WalletTestPasses.pass
        case "family.pkpasses":
            type = "application/vnd.apple.pkpasses"
            body = WalletTestPasses.bundle
        case "broken.pkpass":
            // A pass's type with bytes no reader takes: saved as a download, with its toast.
            type = "application/vnd.apple.pkpass"
        case "invite.ics":
            type = "text/calendar"
            body = SystemTestFiles.event
        case "two.ics":
            type = "text/calendar"
            body = SystemTestFiles.twoEvents
        case "ada.vcf":
            type = "text/vcard"
            body = SystemTestFiles.card
        case "chair.usdz":
            type = "model/vnd.usdz+zip"
            body = SystemTestFiles.model
        case "installer.dmg": type = "application/x-apple-diskimage"
        case "package.pkg": type = "application/octet-stream"
        case "report.pdf":
            type = "application/pdf"
            body = Self.pdf
            if query.contains("attachment") { disposition = "attachment; filename=\"plain-report.pdf\"" }
        case "big.zip":
            type = "application/zip"
            body = Data(count: 6_000_000)
            chunks = 60
            pause = 0.1
        case "slow.zip":
            type = "application/zip"
            body = Data(count: 6_000_000)
            chunks = 120
            pause = 0.25
        case "flaky.zip":
            type = "application/zip"
            body = Data(count: 2_000_000)
            chunks = 20
            pause = 0.1
            flakyLoads += 1
            if flakyLoads == 1 { stopAfter = 6 }
        default:
            let header = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        let dispositionLine = disposition.isEmpty ? "" : "Content-Disposition: \(disposition)\r\n"
        let header = "HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\n\(dispositionLine)"
            + "Content-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(header.utf8), completion: .idempotent)
        let (payload, count, cut) = (body, chunks, stopAfter)
        let size = (payload.count + count - 1) / count
        for index in 0..<count {
            queue.asyncAfter(deadline: .now() + pause * Double(index)) {
                if let cut, index >= cut {
                    if index == cut { connection.cancel() }
                    return
                }
                let range = (index * size)..<min(payload.count, (index + 1) * size)
                let last = index == count - 1
                connection.send(content: payload.subdata(in: range), completion: .contentProcessed { _ in
                    if last { connection.cancel() }
                })
            }
        }
    }

    /// The media pages' shared script. `log(text)` sets the `state` heading. It reports which
    /// fullscreen the page got ("Element fullscreen" from the Fullscreen API, "Native player"
    /// from the video's own presentation), picture in picture, and on leaving fullscreen whether
    /// the page's scroll position came back. `?exit=<s>` leaves native fullscreen after that many
    /// seconds, so a test needs no player buttons, whose labels are the system's.
    private static let mediaScript = """
        <script>
        const v = document.getElementById('v');
        const state = document.getElementById('state');
        const log = (t) => { state.textContent = t; };
        const exitAfter = Number(new URLSearchParams(location.search).get('exit') || 0);
        // `?slack=<pt>`: how far the page may move and still count as kept (a turn reflows it).
        const slack = Number(new URLSearchParams(location.search).get('slack') || 1);
        let scrollAtEntry = 0;
        document.getElementById('fe').textContent = 'Element fullscreen ' + (document.fullscreenEnabled ? 'on' : 'off');
        // The simulator has no picture in picture (Safari's own `document.pictureInPictureEnabled` is false there).
        document.getElementById('pp').textContent = 'Picture in picture ' + (document.pictureInPictureEnabled ? 'on' : 'off');
        const scrollNote = () => Math.abs(scrollY - scrollAtEntry) <= slack ? 'scroll kept' : 'scroll moved ' + Math.round(scrollAtEntry) + ' to ' + Math.round(scrollY);
        v.addEventListener('webkitbeginfullscreen', () => {
          log('Native player');
          if (exitAfter) setTimeout(() => v.webkitExitFullscreen(), exitAfter * 1000);
        });
        // Not when it went on into picture in picture: that has its own words, which these came over.
        v.addEventListener('webkitendfullscreen', () => setTimeout(() => {
          if (v.webkitPresentationMode !== 'picture-in-picture') log('Left native player, ' + scrollNote());
        }, 600));
        // The app turned while the player was up (the page under it turns with it).
        addEventListener('resize', () => {
          if (v.webkitDisplayingFullscreen && innerWidth > innerHeight) document.getElementById('fe').textContent += ', turned';
        });
        document.addEventListener('fullscreenchange', () => {
          if (document.fullscreenElement) {
            log('Element fullscreen');
            if (exitAfter) setTimeout(() => document.exitFullscreen(), exitAfter * 1000);
          } else setTimeout(() => log('Left element fullscreen, ' + scrollNote()), 600);
        });
        v.addEventListener('enterpictureinpicture', () => log('In picture in picture'));
        v.addEventListener('leavepictureinpicture', () => log('Left picture in picture'));
        // Where the small window's video is. WebKit counts a page with one as visible, in another tab and with the
        // app away, so nothing here says that the page was left: the test reads the clock before and after.
        v.addEventListener('timeupdate', () => {
          if (v.webkitPresentationMode === 'picture-in-picture') document.getElementById('pp').textContent = 'Picture in picture at ' + Math.floor(v.currentTime) + ' s';
        });
        v.addEventListener('playing', () => { if (!v.webkitDisplayingFullscreen && state.textContent === 'Video') log('Playing inline'); });
        const fullscreen = () => {
          scrollAtEntry = scrollY;
          const player = document.getElementById('player');
          // What YouTube's and Vimeo's players do: the player's box when the page may go
          // fullscreen, the video's own fullscreen otherwise. A desktop site's player has no such
          // fallback (`/site-player`).
          if (player && document.fullscreenEnabled) player.requestFullscreen();
          else if (window.desktopPlayer) { log("Your browser doesn't support full screen"); return; }
          else v.webkitEnterFullscreen();
          v.play();
        };
        const play = () => { scrollAtEntry = scrollY; v.play(); };
        const pip = () => { v.play(); v.webkitSetPresentationMode('picture-in-picture'); };
        </script>
        """

    private static let mediaButton = "font-size:20px;padding:10px 16px;margin:6px 6px 0 0"

    /// The media pages: a heading that reports what happened (`mediaScript`), a tall block above
    /// the player so fullscreen starts from a scrolled page, and the player.
    private func mediaPage(
        _ title: String, video: String, wrapped: Bool = false, autoplay: Bool = false, desktopPlayer: Bool? = nil,
        top: String = ""
    ) -> String {
        let player = wrapped
            ? "<div id=\"player\" style=\"position:relative;background:#000\">\(video)</div>" : video
        let script = autoplay ? "<script>document.getElementById('v').play().catch(() => {});</script>" : ""
        let site = desktopPlayer.map { desktop in
            "<p id=\"site\">\(desktop ? "Desktop" : "Mobile") player</p>"
                + (desktop ? "<script>window.desktopPlayer = true;</script>" : "")
        } ?? ""
        return html("Plain \(title)", """
            <h1 id="state">Video</h1><p id="fe"></p><p id="pp"></p>\(site)\(top)
            <div style="height:520px;background:linear-gradient(#8ab,#fda);border-radius:8px"></div>
            \(player)
            <p><button id="fs" style="\(Self.mediaButton)" onclick="fullscreen()">Go Fullscreen</button>\
            <button id="play" style="\(Self.mediaButton)" onclick="play()">Play Video</button>\
            <button id="pip" style="\(Self.mediaButton)" onclick="pip()">Start Picture in Picture</button></p>
            <div style="height:900px"></div>
            """ + Self.mediaScript + script)
    }

    private func page(for path: String, userAgent: String) -> (String, String) {
        // `/echo?...`: the query as the server got it (link tracking parameters).
        if path.hasPrefix("/echo") {
            let query = path.split(separator: "?", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
            return ("200 OK", html("Plain Echo", "<h1>Echo</h1><p id=\"query\">query=\(query)</p>"))
        }
        if path.hasPrefix("/place-note?") {
            if let note = String(path.dropFirst(12)).removingPercentEncoding { placeNotes.append(note) }
            return ("200 OK", "")
        }
        let route = path
        // Query strings don't change the page (tests use long tracking addresses).
        let path = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
        // `/tab<n>`: a page in its own strong color with a big number, so frames of the switcher's
        // motion tell every card apart (the strip walks in CaptureTests).
        if path.hasPrefix("/tab"), let n = Int(path.dropFirst(4)) {
            let hue = (n * 47) % 360
            let css = "html,body{margin:0;min-height:100%;background:hsl(\(hue),70%,48%);color:#fff}"
                + "h1{margin:0;padding:48px 24px 0;font:800 120px -apple-system}p{margin:0;padding:8px 24px;font:600 24px -apple-system}"
                + "i{display:block;height:36px;margin:20px 0;background:rgba(0,0,0,.28)}"
            let stripes = String(repeating: "<i></i>", count: 14)
            return ("200 OK", styled("Tab \(n)", css, "<h1>\(n)</h1><p>Tab \(n)</p>" + stripes))
        }
        // `/heavy-tab<n>-<m>`: a page that holds m MB it has written, and says how often it was loaded (device pass).
        if path.hasPrefix("/heavy-tab"), let n = Int(path.dropFirst(10).prefix { $0.isNumber }) {
            heavyLoads[n, default: 0] += 1
            let mb = path.components(separatedBy: "-").last.flatMap { Int($0) } ?? 100
            return ("200 OK", html("Plain Heavy \(n)", """
                <h1>Heavy \(n)</h1><h2>Load \(heavyLoads[n]!)</h2><p id="held">Filling</p><script>
                window.keep = [];
                function fill() {
                  if (window.keep.length >= \(mb) / 10) { document.getElementById('held').textContent = 'Holding \(mb) MB'; return; }
                  const a = new Uint32Array(2621440);
                  let x = 88172645 + window.keep.length;
                  for (let i = 0; i < a.length; i++) { x ^= x << 13; x ^= x >>> 17; x ^= x << 5; a[i] = x; }
                  window.keep.push(a);
                  setTimeout(fill, 0);
                }
                fill();
                </script>
                """))
        }
        // `/upright`: two bands of color at the page's top, magenta then green, each named for
        // accessibility: a screenshot is the right way up when each is found in its own frame
        // (FocusCaptureTests). The page has its own dark style, so Plain never recolors it.
        if path == "/upright" {
            let css = ":root{color-scheme:light dark}body{margin:0}h1,h2{margin:0;height:60px;font-size:20px;line-height:60px}"
                + "h1{background:#f0f;color:#f0f}h2{background:#0f0;color:#0f0}"
            return ("200 OK", styled("Upright", css, "<h1>Magenta Band</h1><h2>Green Band</h2>"))
        }
        // `/titled<n>`: a page whose title runs well past a resting strip tab's (StripCaptureTests).
        if path.hasPrefix("/titled"), let n = Int(path.dropFirst(7)) {
            let title = "Field notes \(n): reading a long page title in the tab strip"
            return ("200 OK", html(title, "<h1>Titled \(n)</h1><p>\(title)</p>"))
        }
        // Post View's stand-ins for the platforms (`-PlainPostViewTestSite`, PostViewTests):
        // `/post/<platform host>/<path>` is a post's own page, `/embed/<platform>/<id>` its
        // embed. Post `ABC123` measures itself as Instagram's embed does and links to its own
        // post (the embed's picture); `GONE99` never does, as Instagram's page for a post it will
        // not show.
        // The carriers' stand-ins (`-PlainPackagePagesTestSite`, PillPackageTests):
        // `/carrier/<carrier host>/<path>` is that carrier's page at that address.
        if path.hasPrefix("/carrier/") {
            return ("200 OK", html("Carrier Tracking", "<h1>Carrier Tracking</h1><p>A carrier's page, as its address says.</p>"))
        }
        if path.hasPrefix("/post/") {
            let id = path.split(separator: "/").last.map(String.init) ?? ""
            return ("200 OK", html("Post Website", "<h1>Post Website \(id)</h1><p>The platform's own page.</p>"))
        }
        if path.hasPrefix("/embed/") {
            let parts = path.split(separator: "/").map(String.init)
            let platform = parts.count > 1 ? parts[1] : "", id = parts.last ?? ""
            if platform == "tiktok" { return ("200 OK", embeddedPlayer(id)) }
            if id != "ABC123" && id != "GONE99" { return ("200 OK", embeddedPost(id, platform: platform)) }
            let measures = id != "GONE99"
            let script = measures ? """
            <script>addEventListener("load", () => parent.postMessage(JSON.stringify({type: "MEASURE", details: {height: 520}}), "*"));</script>
            """ : ""
            return ("200 OK", styled("Embed \(id)", "html,body{margin:0;background:#fff;font:17px -apple-system}a{display:block;height:360px;background:#d63;color:#fff;padding:24px}",
                "<a id=\"picture\" href=\"/post/www.\(platform).com/p/\(id)/\" target=\"_top\">Embedded post \(id)</a><p>Caption of \(id)</p>" + script))
        }
        if path == "/post-links" {
            return ("200 OK", html("Post Links", "<h1>Post Links</h1>"
                + "<p><a href=\"/post/www.instagram.com/p/ABC123/\">Shared post</a></p>"
                + "<p><a href=\"/post/www.instagram.com/p/GONE99/\">Removed post</a></p>"
                + "<p><a href=\"/post/www.instagram.com/p/LONG123/\">Long post</a></p>"
                + "<p><a href=\"/post/www.instagram.com/p/SHORT123/\">Short post</a></p>"
                + "<p><a href=\"/post/x.com/plain/status/20\">Dark post</a></p>"
                + "<p><a href=\"/post/www.tiktok.com/@plain/video/7255379108241198378\">Video post</a></p>"))
        }
        // `/longtitle<n>`: pages with real sites' long title shapes, for short tab titles
        // (ShortTitleCaptureTests): a store's product line, a Q&A site's tag and name, a headline
        // with its section and site.
        if path.hasPrefix("/longtitle"), let n = Int(path.dropFirst(10)) {
            let titles = [
                "Shop: Apple AirPods Pro (2nd Generation) Wireless Ear Buds with USB-C Charging, Up to 2X More Active Noise Cancelling : Electronics",
                "swift - How do I convert a String to an Int in Swift? - Q&A Forum",
                "Storm Darragh: Thousands without power as winds hit 90mph | World | Daily Example",
                "Easy Banana Bread Recipe (Moist and Delicious!) | Example Kitchen",
            ]
            let title = titles[(n - 1) % titles.count]
            return ("200 OK", html(title, "<h1>Long title \(n)</h1><p>\(title)</p>"))
        }
        if path.hasPrefix("/place/") {
            return ("200 OK", html("Plain Place", "<h1>Place</h1>" + PlacePage.body(String(path.dropFirst(7))) + PlacePage.script))
        }
        if path == "/keep" || path == "/keep?set=1" {
            return ("200 OK", html("Plain Keep", Self.keepPage))
        }
        switch path {
        case "/_meetups/r.php":
            // An address the bundled pages list blocks (`$document`: `/_meetups/r.php?click_id=`).
            return ("200 OK", html("Plain Ad Landing", "<h1>Ad Landing</h1><p>Opened anyway.</p>"))
        case "/checkout", "/checkout-card":
            // A shop's checkout as real ones are built (AutoFillTests): labelled fields with the
            // standard's autocomplete names, a state list, and the card with its security code.
            // `/checkout-card` is the payment step alone.
            return ("200 OK", styled("Plain Checkout", Self.checkoutCSS, Self.checkoutPage(cardOnly: path == "/checkout-card")))
        case "/checkout-done":
            return ("200 OK", styled("Order placed", Self.checkoutCSS, "<main><h1>Thanks, your order is placed.</h1></main>"))
        case "/checkout-frame":
            // The shop's page with the card in a payment provider's frame from another site.
            return ("200 OK", styled("Plain Checkout", Self.checkoutCSS, """
                <main><h1>Checkout</h1><h2>Payment</h2>
                <iframe id="pay" title="Card" style="width:100%;height:230px;border:0"></iframe></main>
                <script>
                  // The same server under its other name: another site to the browser.
                  const other = location.hostname === 'localhost' ? location.origin.replace('localhost', '127.0.0.1') : location.origin.replace('127.0.0.1', 'localhost');
                  document.getElementById('pay').src = other + '/checkout-card';
                </script>
                """))
        case "/a":
            return ("200 OK", html("Plain Test A", "<h1>Page A</h1><p><a href=\"/b\">Go to B</a></p>"))
        case "/opener-long":
            return ("200 OK", html("Plain Long Opener", "<h1>Long Opener</h1><p><a href=\"/long\" target=\"_blank\">Open the long page</a></p>"))
        case "/opener":
            // A link that opens a new tab, and an ordinary one (the link menu's preview).
            let paragraphs = (1...30).map { "<p>Line \($0) of the page that opens a new tab.</p>" }
            return ("200 OK", html("Plain Opener", "<h1>Opener Page</h1>"
                + "<p><a id=\"newtab\" href=\"/b\" target=\"_blank\">Open B in a new tab</a></p>"
                + "<p><a id=\"plain\" href=\"/long\">Read the long page</a></p>" + paragraphs.joined()))
        case "/closes-itself-opener":
            return ("200 OK", html("Plain Closing Opener", "<h1>Closing Opener</h1><p><a href=\"/closes-itself\" target=\"_blank\">Open it</a></p>"))
        case "/closes-itself":
            // `window.close()` some time after it shows (`PrivateLockTests`).
            return ("200 OK", html("Plain Closing Page", "<h1>Closes Itself</h1><script>setTimeout(() => window.close(), 25000)</script>"))
        case "/b":
            return ("200 OK", html("Plain Test B", "<h1>Page B</h1>"))
        case "/key-count", "/tally":
            // Count the key presses the page itself receives (GestureTests: a key typed right
            // after a tab switch reaches the page on screen, never the one that left).
            let heading = path == "/key-count" ? "Key Count" : "Key Count Two"
            return ("200 OK", html("Plain " + heading, "<h1>\(heading)</h1><p id=\"n\">Keys 0</p>"
                + "<script>let n = 0; addEventListener('keydown', () => { n += 1; "
                + "document.getElementById('n').textContent = 'Keys ' + n })</script>"))
        case "/popper":
            // A page that opens a window by itself, a moment after it shows, with no tap
            // (PopupNoticeTests): Plain holds it back and says so once.
            let paragraphs = (1...30).map { "<p>Line \($0) of a page that opens a pop-up by itself.</p>" }
            return ("200 OK", html("Plain Popper", "<h1>Popper Page</h1>" + paragraphs.joined()
                + "<script>setTimeout(() => window.open('/popped'), 1200)</script>"))
        case "/popped":
            return ("200 OK", html("Plain Popped", "<h1>Popped Page</h1><p id=\"opener\"></p>"
                + "<script>document.getElementById('opener').textContent = window.opener ? 'Has its opener' : 'No opener'</script>"))
        case "/schemes":
            let later = { (id: String) in "setTimeout(() => document.getElementById('\(id)').click(), 2500)" }
            return ("200 OK", html("Plain Schemes", """
                <h1>Schemes</h1>
                <p><a id="app" href="spotify:track:1">Open in Spotify</a></p>
                <p><a id="run" href="shortcuts://run-shortcut?name=Plain">Run a shortcut</a></p>
                <p><a id="mail" href="mailto:someone@example.com">Send mail</a></p>
                <p><button id="laterApp" style="font-size:20px;padding:10px" onclick="\(later("app"))">Script app later</button></p>
                <p><button id="laterMail" style="font-size:20px;padding:10px" onclick="\(later("mail"))">Script mail later</button></p>
                """))
        case "/closer-opener":
            // A link to a page that closes itself (TabCloseTests: `window.close()` is a close).
            return ("200 OK", html("Plain Closer Opener", "<h1>Closer Opener</h1>"
                + "<p><a id=\"closer\" href=\"/closer\" target=\"_blank\">Open the closer</a></p>"))
        case "/closer":
            return ("200 OK", html("Plain Closer", "<h1>Closer Page</h1>"
                + "<p><button id=\"close\" onclick=\"window.close()\">Close this tab</button></p>"))
        case "/history-later":
            // History that changes on its own, 4 s after a tap (StateRulesTests: Forward waits
            // for a finger on the bar): a pushed entry ends the forward list, a back makes one.
            let later = { (js: String) in "onclick=\"setTimeout(function(){\(js)},4000)\"" }
            return ("200 OK", html("Plain History Later", "<h1>History Later</h1>"
                + "<p><a href=\"/b\">Go to B</a></p>"
                + "<p><button \(later("history.pushState(null,'','/history-later#later')"))>Push later</button></p>"
                + "<p><button \(later("history.back()"))>Back later</button></p>"))
        case "/c":
            return ("200 OK", html("Plain Test C", "<h1>Page C</h1><p>A third page, for tab switching.</p>"))
        case "/launch-slow":
            // The first answer is the page left behind (blue, as `/launch`); a later one is the live
            // page after a relaunch, green, so a shot tells the picture from the page.
            slowLaunches += 1
            let ground = slowLaunches > 1 ? "#1FA855" : "#2973FF"
            return ("200 OK", html("Plain Launch", "<style>html,body{background:\(ground);color:#fff;min-height:100%}</style>"
                + "<h1>Launch Page</h1><p>The last tab, back from the first frame.</p>"))
        case "/launch":
            // A page in one strong color, so a screenshot tells it from Plain's paper at a glance
            // (the launch tests: the last tab's picture must be on the very first screen).
            return ("200 OK", html("Plain Launch", "<style>html,body{background:#2973FF;color:#fff;min-height:100%}</style>"
                + "<h1>Launch Page</h1><p>The last tab, back from the first frame.</p>"))
        case "/downloads":
            let links: [(String, String)] = [
                ("/dl/attachment.txt", "Attachment"), ("/dl/archive.zip", "Zip archive"),
                ("/dl/installer.dmg", "Disk image"), ("/dl/package.pkg", "Installer package"),
                ("/dl/report.pdf", "PDF to read"), ("/dl/report.pdf?attachment", "PDF to save"),
                ("/dl/big.zip", "Big file"), ("/dl/slow.zip", "Slow file"), ("/dl/flaky.zip", "Flaky file"),
            ]
            let list = links.map { "<p><a href=\"\($0.0)\">\($0.1)</a></p>" }.joined()
            let script = """
                <script>
                const blob = new Blob(['Made by the page.'], {type: 'text/plain'});
                document.getElementById('blob').href = URL.createObjectURL(blob);
                </script>
                """
            return ("200 OK", html("Plain Downloads", "<h1>Downloads</h1>" + list
                + "<p><a download href=\"/dl/page.txt\">Download attribute</a></p>"
                + "<p><a id=\"blob\" download=\"blob-notes.txt\" href=\"#\">Blob link</a></p>"
                + "<p><a download=\"data-notes.txt\" href=\"data:text/plain;charset=utf-8,Made%20from%20a%20data%20URL.\">Data link</a></p>"
                + script))
        case "/details":
            // Phone numbers, addresses, dates and flights become tappable; an order number not.
            return ("200 OK", html("Plain Details", "<h1>Details</h1>"
                + "<p>Call us at (415) 555-0132.</p>"
                + "<p>Visit 1 Infinite Loop, Cupertino, CA 95014.</p>"
                + "<p>Join us on March 3, 2027 at 3 PM.</p>"
                + "<p>Flight UA 857 lands at noon.</p>"
                + "<p>Order number 784512369021</p>"
                + "<p><a href=\"/a\">A plain link</a></p>"))
        case "/picture":
            return ("200 OK", html("Plain Picture", "<h1>Picture</h1>"
                + "<img src=\"/sunset.svg\" alt=\"Lone sunset\" style=\"width:100%;height:260px;border-radius:8px\">"))
        case "/special":
            return ("200 OK", html("Plain Special", "<h1>Special Files</h1>"
                + "<p><a href=\"/dl/invite.ics\">Add to Calendar</a></p>"
                + "<p><a href=\"/dl/ada.vcf\">Add Contact</a></p>"
                + "<p><a href=\"/dl/chair.usdz\">View in AR</a></p>"
                + "<p><a href=\"/dl/two.ics\">Two events</a></p>"))
        case "/wallet":
            return ("200 OK", html("Plain Wallet", "<h1>Wallet</h1>"
                + "<p><a href=\"/dl/ticket.pkpass\">Add to Apple Wallet</a></p>"
                + "<p><a href=\"/dl/family.pkpasses\">Add both passes</a></p>"
                + "<p><a target=\"_blank\" href=\"/dl/ticket.pkpass\">Pass in a new tab</a></p>"
                + "<p><a href=\"/dl/broken.pkpass\">Broken pass</a></p>"))
        case "/files":
            return ("200 OK", html("Plain Files", "<h1>Files</h1><p><a href=\"/file.txt\">Download notes</a></p>"))
        case "/file.txt":
            return ("200 OK", "Notes from the Plain test server.\n")
        case "/fresh":
            freshLoads += 1
            let cache = cacheHeaders.isEmpty ? "none" : cacheHeaders
            // The picture may be cached for an hour; its count says how often it was fetched before
            // this page (a reload from the origin fetches it again).
            return ("200 OK", html("Plain Fresh", "<h1>Fresh \(freshLoads)</h1><p>Cache \(cache)</p>"
                + "<p>Picture \(freshPictureLoads)</p><img src=\"/fresh.svg\" width=\"40\" height=\"40\" alt=\"\">"))
        case "/fresh.svg":
            freshPictureLoads += 1
            return ("200 OK", "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"40\" height=\"40\"><rect width=\"40\" height=\"40\" fill=\"#2973FF\"/></svg>")
        case "/count":
            loads += 1
            return ("200 OK", html("Plain Counter", "<h1>Load \(loads)</h1>"))
        case "/turn":
            // A long page that says where it is: `Turn band` spans the page's content box (its
            // frame on screen gives the margins either side), `turn` shows its scroll position and width once
            // it rests, `widths` every width it stayed at for 100 ms or more since it loaded (a
            // turn of the phone must rest only at the two the screen has, and bring the reader
            // back exactly), `every` each width a resize brought, however briefly.
            let paragraphs = (1...90).map {
                "<p>Paragraph \($0). A turn of the phone lays the page out for the other width, and back upright it must be where the reader left it.</p>"
            }
            let script = """
                <script>
                const turn = document.getElementById('turn'), widths = document.getElementById('widths');
                const every = document.getElementById('every');
                const seen = [innerWidth], brief = [];
                let rest, held;
                const note = () => { turn.textContent = 'Turn scroll ' + scrollY.toFixed(2) + ' width ' + innerWidth; };
                const later = () => { clearTimeout(rest); rest = setTimeout(note, 400); };
                const show = () => {
                  widths.textContent = 'Widths ' + seen.join(' ');
                  every.textContent = 'Every ' + brief.join(' ');
                };
                addEventListener('scroll', later);
                addEventListener('resize', () => {
                  const width = innerWidth;
                  clearTimeout(held);
                  // Still at that width 100 ms on: it rested there (WebKit need not send another
                  // resize when a passing width goes back, so the width is read again).
                  held = setTimeout(() => {
                    if (innerWidth === width && seen[seen.length - 1] !== width) seen.push(width);
                    if (innerWidth !== width && seen[seen.length - 1] !== innerWidth) seen.push(innerWidth);
                    show();
                  }, 100);
                  if (brief[brief.length - 1] !== width) brief.push(width);
                  show();
                  later();
                });
                show();
                note();
                </script>
                """
            return ("200 OK", html("Plain Turn", "<h1>Turn</h1><div role=\"img\" aria-label=\"Turn band\" style=\"height:12px;background:#2973FF\"></div><p id=\"turn\">Turn</p><p id=\"widths\">Widths</p><p id=\"every\">Every</p>"
                + paragraphs.joined() + script))
        case "/pinch":
            // A wide block in the middle of the page, below any top bar, for a pinch whose two
            // fingers both land on the page (GestureTests).
            return ("200 OK", html("Plain Pinch", "<h1>Pinch</h1><div role=\"img\" aria-label=\"Pinch area\" "
                + "style=\"width:80%;height:360px;margin:24px auto;background:#E8EEF9\"></div>"))
        case "/pinch-article":
            // The article with the pinch block high in it: pinch to summarize (GestureTests).
            let paragraphs = (1...12).map {
                "<p>Paragraph \($0) of the article. Reading on a phone should feel calm: the text sets the pace, the "
                    + "margins give it room, and nothing moves unless you ask it to.</p>"
            }
            let body = "<article><h1>Pinch Article</h1><p class=\"byline\">By Plain Tester</p>"
                + "<div role=\"img\" aria-label=\"Pinch area\" style=\"width:80%;height:360px;margin:24px auto;background:#E8EEF9\"></div>"
                + paragraphs.joined() + "</article>"
            return ("200 OK", html("Pinch Article", body))
        case "/long":
            let paragraphs = (1...80).map {
                "<p>Paragraph \($0). A browser shows pages, and Plain promises nothing extra: the page gets the screen, and the chrome steps aside while you read.</p>"
            }
            return ("200 OK", html("Plain Long Read", "<h1>Long Read</h1>" + paragraphs.joined()))
        case "/frameless", "/frameless-greedy", "/frameless-asks-late", "/frameless-fields":
            // A long page with everything that must end frameless mode in reach (FramelessTests), and a
            // count of the taps the page got. The greedy one takes every touch once it is scrolled; the late one
            // asks for another app 12 s after its component took the keys. The one with fields has them in the page
            // itself, one of them without a keyboard on screen, as with a real one.
            let paragraphs = (1...80).map {
                "<p>Paragraph \($0). A browser shows pages, and Plain promises nothing extra: the page gets the screen.</p>"
            }
            let css = "nav{position:fixed;top:100px;right:0;width:150px;background:#fff;padding:8px}"
                + "nav>x-box{height:0;margin:0}nav>:not(x-box){display:block;width:130px;height:40px;font-size:17px;margin:6px 0}nav>span{height:24px!important}iframe{border:0}"
                // All of it within reach on a phone on its side.
                + "@media(max-height:500px){nav{top:8px;width:290px;columns:2}}"
            let greedy = path == "/frameless-greedy"
                ? "addEventListener('touchstart',(e)=>{if(scrollY>600)e.preventDefault()},{passive:false});" : ""
            let late = path == "/frameless-asks-late" ? "setTimeout(()=>{location='shortcuts://run-shortcut?name=Plain'},12000)" : ""
            let fields = path == "/frameless-fields"
                ? "<input aria-label=\"Page field\"><input aria-label=\"Quiet field\" inputmode=\"none\">"
                : "<iframe src=\"http://127.0.0.1:\(port)/frameless-field\"></iframe>"
            return ("200 OK", styled("Frameless", css, """
                <h1>Frameless Page</h1>
                <nav><a href="http://127.0.0.1:\(port)/b">Elsewhere</a><button onclick="alert('Asked')">Ask</button>
                <button onclick="inside.focus();\(late)">Component</button><x-box></x-box>
                <button onclick="setTimeout(()=>{location='http://127.0.0.1:\(port)/b'},1500)">Leave soon</button>
                <button onclick="location='shortcuts://run-shortcut?name=Plain'">Other app</button>
                <span id="taps">Taps 0</span>\(fields)</nav>
                <script>const root=document.querySelector('x-box').attachShadow({mode:'closed'}),inside=document.createElement('p');inside.tabIndex=0;root.append(inside);let taps=0;document.addEventListener('click',()=>{document.getElementById('taps').textContent='Taps '+(++taps)});\(greedy)</script>
                """ + paragraphs.joined()))
        case "/frameless-article", "/frameless-article-leaves", "/frameless-article-asks":
            // An article to pinch wherever it is scrolled; a while after two fingers touched it the second one
            // goes to another site by itself, and the third asks for another app, then something in its own name.
            let paragraphs = (1...40).map {
                "<p>Paragraph \($0) of the article. Reading on a phone should feel calm: the text sets the pace, the "
                    + "margins give it room, and nothing moves unless you ask it to.</p>"
            }
            let leaves = path.hasSuffix("leaves")
                ? "<script>let gone=0;addEventListener('touchstart',(e)=>{if(e.touches.length>1&&!gone++)setTimeout(()=>{location='http://127.0.0.1:\(port)/b'},3000)},{passive:true})</script>" : ""
            let asks = path.hasSuffix("asks")
                ? "<script>let asked=0;addEventListener('touchstart',(e)=>{if(e.touches.length<2||asked++)return;"
                    + "setTimeout(()=>{location='shortcuts://run-shortcut?name=Plain'},3000);setTimeout(()=>{alert('Still here')},5000)},{passive:true})</script>" : ""
            return ("200 OK", html("Frameless Article", "<article><h1>Frameless Article</h1><p class=\"byline\">By Plain Tester</p>"
                + paragraphs.joined() + "</article>" + leaves + asks))
        case "/frameless-link", "/frameless-focus", "/frameless-short", "/frameless-inner", "/frameless-endless", "/frameless-menu":
            // Pages to go to and from while frameless. One link leads where `?` says ("+" before it: in a new
            // tab), and one button goes back. One page takes the keys for a search field by itself, one is shorter
            // than the screen, one scrolls inside an element, and one never ends its load. One has a menu in an
            // element that takes the focus and is gone once the menu is closed.
            let query = path == route ? "" : String(route.dropFirst(path.count + 1))
            let isNewTab = query.hasPrefix("+")
            let link = query.isEmpty ? "" : "<a href=\"\((isNewTab ? String(query.dropFirst()) : query).removingPercentEncoding ?? "")\"\(isNewTab ? " target=\"_blank\"" : "")>Onward</a>"
            let css = "nav{position:fixed;top:110px;right:0;z-index:1;background:#fff;padding:14px}"
                + "nav>*{display:block;font-size:20px;margin:10px 0}#menu{padding:20px;border:1px solid}"
            let paragraphs = (1...(path == "/frameless-short" ? 1 : 60)).map { "<p>Paragraph \($0). The page gets the screen, on this site and on the next one.</p>" }.joined()
            let body = switch path {
            case "/frameless-focus": "<input id=\"q\" aria-label=\"Search field\" autofocus><button style=\"font-size:20px\" onclick=\"q.blur();setTimeout(()=>q.focus(),1500)\">Focus soon</button>" + paragraphs + "<script>document.getElementById('q').focus()</script>"
            case "/frameless-inner": "<div style=\"position:fixed;inset:0;overflow:auto\">" + paragraphs + "</div>"
            case "/frameless-endless": paragraphs + "<img src=\"/held\">"
            case "/frameless-menu": "<button style=\"font-size:20px\" onclick=\"openMenu()\">Open menu</button>" + paragraphs
                + "<script>function openMenu(){const m=document.createElement('div');m.id='menu';m.tabIndex=0;m.innerHTML='<button style=\"font-size:20px\" onclick=\"menu.remove()\">Close menu</button>';document.querySelector('nav').append(m);m.focus()}</script>"
            default: paragraphs
            }
            return ("200 OK", styled("Frameless Way", css, "<h1>\(path.dropFirst("/frameless-".count).capitalized) Page</h1><nav>\(link)<button onclick=\"history.length > 1 ? history.back() : window.close()\">Return</button></nav>" + body))
        case "/frameless-field":
            return ("200 OK", html("Field", "<input aria-label=\"Framed field\" style=\"width:100px;height:30px;font-size:17px\">"))
        case "/ground-dark", "/ground-grey", "/ground-busy":
            // Grounds under the phone bar's grabber (GrabberCaptureTests): a page of its own dark
            // design, a mid-grey one (the grabber's own tone), and a busy, photo-like one.
            let paragraphs = (1...40).map { "<p>Paragraph \($0). What sits under the bar decides what the grabber must stand off.</p>" }
            let css: String
            switch path {
            case "/ground-dark": css = "html,body{background:#0d0d0f;color:#e8e8ea}"
            case "/ground-grey": css = "html,body{background:#7a7f85;color:#111}"
            default:
                css = "html,body{color:#fff;text-shadow:0 1px 2px #000;background:"
                    + "radial-gradient(circle at 20% 30%,#ffcf4a 0 8%,transparent 9%),"
                    + "radial-gradient(circle at 70% 60%,#1b6fd8 0 12%,transparent 13%),"
                    + "repeating-linear-gradient(45deg,#2f7d4a 0 14px,#d9d2c3 14px 22px,#8a3b2e 22px 40px),"
                    + "linear-gradient(#5aa0e0,#1c2a3a);background-attachment:fixed}"
            }
            return ("200 OK", styled("Plain Ground", css, "<h1>Ground</h1><p><a style=\"color:inherit\" href=\"\(path)\">The same ground</a></p>" + paragraphs.joined(),
                                     head: path == "/ground-dark" ? "<meta name=\"color-scheme\" content=\"dark\">" : ""))
        case "/long-viewport":
            // The layout viewport as the page sees it: a bar that moves without relaying out the
            // page never changes its height (BarScrollMotionTests).
            let paragraphs = (1...120).map {
                "<p>Paragraph \($0). The bar follows the finger and the page keeps its layout while it moves.</p>"
            }
            let line = "<p id=\"viewport\">Viewport heights</p>"
            let script = "<script>let resizes = 0, low = innerHeight, high = innerHeight; const line = document.getElementById('viewport');"
                + " const say = () => { line.textContent = 'Viewport heights ' + low + ' to ' + high + ', resizes ' + resizes; };"
                + " addEventListener('resize', () => { resizes += 1; low = Math.min(low, innerHeight); high = Math.max(high, innerHeight); say(); });"
                + " say();</script>"
            return ("200 OK", html("Plain Long Viewport", "<h1>Long Viewport</h1>" + line + paragraphs.joined() + script))
        case "/smooth-top":
            // The long page with a button that scrolls back to the top smoothly, as many sites'
            // "back to top" buttons do (StripCollapseTests: the last step under a top bar).
            let paragraphs = (1...80).map { "<p>Paragraph \($0). A smooth scroll back to the top ends where the page rests.</p>" }
            let button = "<button id=\"top\" style=\"position:fixed;right:20px;bottom:40px;font:600 20px -apple-system;padding:14px 20px\" "
                + "onclick=\"window.scrollTo({top: 0, behavior: 'smooth'})\">Back to top</button>"
            return ("200 OK", html("Plain Smooth Top", "<h1>Long Read</h1>" + paragraphs.joined() + button))
        case "/long-count":
            // The long page with a load count: a reload says it came back ("Load 2").
            loads += 1
            let paragraphs = (1...80).map { "<p>Paragraph \($0). A reload from the page's top lands at its top.</p>" }
            return ("200 OK", html("Plain Long Count", "<h1>Long Count</h1><p>Load \(loads)</p>" + paragraphs.joined()))
        case "/light-theme":
            // A light-only page that names a white theme color, no sticky header.
            let paragraphs = (1...60).map { "<p>Line \($0). A light page that names its theme color.</p>" }
            return ("200 OK", styled("Plain Light Theme", "body{margin:0;background:#fff;color:#1d1d1f}main{padding:0 16px}",
                                     "<main><h1>Light Theme</h1>" + paragraphs.joined() + "</main>",
                                     head: "<meta name=\"theme-color\" content=\"#ffffff\">"))
        case "/light-sticky", "/sticky-solid", "/light-sticky-glass", "/light-sticky-theme":
            // A light-only page with a white sticky header, solid or translucent glass (a
            // documentation site's local nav). Darkened by Page Appearance, the status area above
            // the header must follow its converted color, not its own white.
            // "/sticky-solid": the solid page under an address no other one starts with, for a
            // test that types it after the glass one (the field would complete "-glass").
            let glass = path != "/light-sticky" && path != "/sticky-solid"
            let ground = glass ? "background:rgba(255,255,255,.72);-webkit-backdrop-filter:saturate(180%) blur(20px)" : "background:#fff"
            let header = "<header style=\"position:sticky;top:0;height:52px;\(ground);border-bottom:1px solid #d2d2d7;"
                + "color:#1d1d1f;font-weight:600;display:flex;align-items:center;padding:0 16px;z-index:2\">Sticky Nav</header>"
            let paragraphs = (1...60).map { "<p>Line \($0). A light page with a header that stays at the top.</p>" }
            return ("200 OK", styled("Plain Light Sticky", "body{margin:0;background:#fff;color:#1d1d1f}main{padding:0 16px}",
                                     "<div style=\"height:44px;background:#f5f5f7\"></div>" + header
                                        + "<main><h1>Light Sticky</h1>" + paragraphs.joined() + "</main>",
                                     head: path == "/light-sticky-theme" ? "<meta name=\"theme-color\" content=\"#ffffff\">" : ""))
        case "/footer":
            // A long page with a fixed footer, like a cookie bar or an app's tab bar: the resting
            // toolbar must never cover it.
            let paragraphs = (1...60).map {
                "<p>Line \($0). Fixed page footers sit on the page's bottom edge, which the toolbar covers unless the page knows about it.</p>"
            }
            let footer = "<div style=\"position:fixed;left:0;right:0;bottom:0;padding:14px 20px;"
                + "background:#2973FF;color:#fff;font-weight:600\">Fixed Footer</div>"
            return ("200 OK", html("Plain Footer", "<h1>Footer Page</h1>" + paragraphs.joined() + "<p>End of page.</p>" + footer))
        case "/app-bar":
            // The common site app bar: fixed, slides away as the page scrolls down and comes back
            // as it scrolls up (StickyHeaderTests). `headerBox` spans it, for its frame.
            let paragraphs = (1...80).map { "<p>Line \($0). The app bar hides while you read and comes back when you scroll up.</p>" }
            let bar = "<header id=\"bar\" style=\"position:fixed;top:0;left:0;right:0;height:56px;background:#6A3FB5;color:#fff;"
                + "font-weight:700;display:flex;align-items:center;padding:0 16px;z-index:2;transition:transform .2s\">"
                + "<span role=\"img\" aria-label=\"headerBox\" style=\"position:absolute;inset:0\"></span>App Bar</header>"
            let script = "<script>let last = scrollY; addEventListener('scroll', () => { const y = scrollY;"
                + " if (Math.abs(y - last) < 4) return; document.getElementById('bar').style.transform ="
                + " y > last && y > 56 ? 'translateY(-100%)' : ''; last = y; }, { passive: true });</script>"
            return ("200 OK", styled("Plain App Bar Page", "body{margin:0;background:#fff;color:#222}main{padding:56px 16px 0}",
                bar + "<main><h1>App Bar Page</h1>" + paragraphs.joined() + "<p>End of page.</p></main>" + script))
        case "/fixed-header", "/sticky-header", "/dark-header":
            // Long pages with a header like most news and shop sites have: `position: fixed`
            // (the body leaves room for it), `position: sticky`, and a dark page with a fixed
            // black header. On the Duo's inner screen WebKit fills an obscured top inset above
            // such a header with its color; the top bar's inset must leave no such band.
            let fixed = path != "/sticky-header"
            let dark = path == "/dark-header"
            let color = dark ? "#000" : fixed ? "#C0392B" : "#1F6F43"
            let name = dark ? "Dark Header Page" : fixed ? "Fixed Header Page" : "Sticky Header Page"
            let header = "<header style=\"position:\(fixed ? "fixed" : "sticky");top:0;left:0;right:0;height:56px;"
                + "background:\(color);color:#fff;font-weight:700;display:flex;align-items:center;padding:0 16px;"
                + "z-index:2\"><span role=\"img\" aria-label=\"headerBox\" style=\"position:absolute;inset:0\"></span>"
                + "\(fixed ? "Fixed" : "Sticky") Header</header>"
            let paragraphs = (1...60).map {
                "<p>Line \($0). A header that stays at the top is fine; a band of its color above it is not.</p>"
            }
            let css = "body{margin:0;background:\(dark ? "#121212" : "#fff");color:\(dark ? "#eee" : "#222")}"
                + "main{padding:\(fixed ? "56px" : "0") 16px 0}"
            return ("200 OK", styled("Plain \(name)", css, header + "<main><h1>\(name)</h1><p>First line of the page.</p>"
                + paragraphs.joined() + "<p>End of page.</p></main>"))
        case "/light-site", "/light-site-2":
            // A site designed only in light: white page, a colored header, a grey card, pictures,
            // an emoji. Dark pages darkens it while Plain is dark.
            let photo = "data:image/svg+xml;utf8,<svg xmlns='http://www.w3.org/2000/svg' width='300' height='120'>"
                + "<defs><linearGradient id='g' x1='0' x2='1'><stop offset='0' stop-color='%23ff9a3c'/>"
                + "<stop offset='1' stop-color='%233c7dff'/></linearGradient></defs><rect width='300' height='120' fill='url(%23g)'/>"
                + "<circle cx='240' cy='40' r='22' fill='%23fff3b0'/></svg>"
            let paragraphs = (1...60).map {
                "<p>Paragraph \($0). This site was only ever designed in light colors, like most of the web.</p>"
            }
            let body = "<header style=\"background:#2973FF;color:#fff;padding:12px 16px;font-weight:700\">Light Site</header>"
                + "<main style=\"padding:0 16px\"><h1>Light Only</h1>"
                // At most phone width: across the Duo's inner screen a full-width picture would be
                // most of the first screen, and a page that is mostly picture is not offered dark
                // pages (`FixedChoices.darkPagesLightSamplesNeeded`). This page is a light one.
                + "<img src=\"\(photo)\" alt=\"Sunset\" style=\"width:100%;max-width:400px;border-radius:8px\">"
                + "<div style=\"background:#f2f2f2;border:1px solid #ddd;border-radius:8px;padding:12px;margin:12px 0\">"
                + "A grey card with a <a href=\"/a\">blue link</a> and an emoji 🌅.</div>"
                + paragraphs.joined() + "</main>"
                // The scroll proxy for the dark pages perf test: frames drawn while scrolling,
                // and how many took longer than 25 ms.
                + "<p id=\"stats\" style=\"padding:0 16px\">Frames: 0, long: 0, worst: 0</p><script>"
                + "let last = 0, frames = 0, long = 0, worst = 0, scrolled = 0, shown = '';"
                + "addEventListener('scroll', () => { scrolled = performance.now(); }, { passive: true });"
                + "const tick = (t) => { if (last && t - scrolled < 150) { const d = t - last; frames++;"
                + " if (d > 25) long++; worst = Math.max(worst, d); } last = t; requestAnimationFrame(tick); };"
                + "requestAnimationFrame(tick);"
                + "setInterval(() => { const text = `Frames: ${frames}, long: ${long}, worst: ${Math.round(worst)}`;"
                + " if (text !== shown) { shown = text; document.getElementById('stats').textContent = text; } }, 500);"
                + "</script>"
            return ("200 OK", styled("Plain Light Site", "body{background:#fff;color:#222;margin:0}", body))
        case "/dark-only-site":
            // A site designed only in dark, the mirror of `/light-site`: a near-black page, a
            // colored header, a raised card, a picture, an emoji. Light lightens it.
            let photo = "data:image/svg+xml;utf8,<svg xmlns='http://www.w3.org/2000/svg' width='300' height='120'>"
                + "<defs><linearGradient id='g' x1='0' x2='1'><stop offset='0' stop-color='%23ff9a3c'/>"
                + "<stop offset='1' stop-color='%233c7dff'/></linearGradient></defs><rect width='300' height='120' fill='url(%23g)'/>"
                + "<circle cx='240' cy='40' r='22' fill='%23fff3b0'/></svg>"
            let paragraphs = (1...60).map {
                "<p>Paragraph \($0). This site was only ever designed in dark colors, like many apps on the web.</p>"
            }
            let body = "<header style=\"background:#2973FF;color:#fff;padding:12px 16px;font-weight:700\">Dark Site</header>"
                + "<main style=\"padding:0 16px\"><h1>Dark Only</h1>"
                + "<img src=\"\(photo)\" alt=\"Sunset\" style=\"width:100%;border-radius:8px\">"
                + "<div class=\"card\">A raised card with a <a href=\"/a\">blue link</a>, "
                + "<span class=\"muted\">secondary text</span> and an emoji 🌅.</div>"
                + paragraphs.joined() + "</main>"
            let css = "body{background:#0d1117;color:#e6edf3;margin:0}a{color:#58a6ff}.muted{color:#8b949e}"
                + ".card{background:#161b22;border:1px solid #30363d;border-radius:8px;padding:12px;margin:12px 0;"
                + "box-shadow:0 4px 12px rgba(0,0,0,.5)}"
            return ("200 OK", styled("Plain Dark Only Site", css, body))
        case "/dark-player-site":
            // Dark for what it shows, not by design: a player over most of the screen. Light
            // leaves it as made, and nothing is suggested on it.
            let css = "body{background:#0b0b0c;color:#eee;margin:0}main{padding:0 16px}"
                + "video{display:block;width:100vw;height:60vh;background:#000}"
            return ("200 OK", styled("Plain Dark Player", css, "<video></video><main><h1>Dark Player</h1><p>1 h 52 min</p></main>"))
        case "/dark-site":
            // A site with its own dark design: Plain leaves it alone.
            let paragraphs = (1...30).map { "<p>Paragraph \($0). This site has its own dark design.</p>" }
            let css = "body{background:#fff;color:#222;margin:0;padding:0 16px}"
                + "@media (prefers-color-scheme: dark){body{background:#1b1430;color:#e9e3ff}h1{color:#c8b6ff}}"
            return ("200 OK", styled("Plain Dark Site", css, "<h1>Own Dark Design</h1>" + paragraphs.joined(),
                                     head: "<meta name=\"color-scheme\" content=\"light dark\">"))
        case "/fold":
            // Desktop or mobile across the fold: the heading says which page the server sent, the
            // first load scrolls paragraph 40 to the top, and a field to type in.
            let desktop = !userAgent.contains("Mobile")
            let paragraphs = (1...80).map { "<p id=\"p\($0)\">Fold paragraph \($0). The quick brown fox jumps over the lazy dog, again and again, so the line wraps.</p>" }
            let scroll = "<script>if(!sessionStorage.getItem('fold')){sessionStorage.setItem('fold','1');"
                + "addEventListener('load',()=>document.getElementById('p40').scrollIntoView())}</script>"
            return ("200 OK", html("Plain Fold", "<h1>\(desktop ? "Desktop" : "Mobile") UA</h1>"
                + "<input id=\"field\" placeholder=\"Type here\">" + paragraphs.joined() + scroll))
        case "/ua":
            let desktop = !userAgent.contains("Mobile")
            return ("200 OK", html("Plain UA", "<h1>\(desktop ? "Desktop" : "Mobile") UA</h1>"))
        case "/blocking":
            return ("200 OK", html("Plain Blocking", """
                <h1 id="state">Checking</h1>
                <script>function done(text) { document.getElementById('state').textContent = text; }</script>
                <script src="/jquery.overlayad.js" onload="done('Ad loaded')" onerror="done('Ad blocked')"></script>
                """))
        // Google Tag Manager, which the bundled lists block outright (the Privacy Report): blocked
        // before it reaches the network, so nothing leaves the simulator.
        case "/trackers":
            return ("200 OK", html("Plain Trackers", """
                <h1 id="state">Checking</h1>
                <script>function done(text) { document.getElementById('state').textContent = text; }</script>
                <script src="https://www.googletagmanager.com/gtm.js?id=GTM-PLAINTEST" onload="done('Tracker loaded')" onerror="done('Tracker blocked')"></script>
                """))
        case "/jquery.overlayad.js":
            return ("200 OK", "window.plainAd = true;")
        case "/clutter":
            // Hide Distracting Items (HideItemsTests): a promo box, a sidebar ad, an article.
            let css = "body{margin:0;font:17px -apple-system}#promo-box{margin:12px;padding:24px;background:#ffd84d;"
                + "font:700 22px -apple-system;border-radius:12px}aside.sidebar-ad{margin:12px;padding:20px;"
                + "background:#e0ecff;border-radius:12px}main{padding:0 16px}"
            let paragraphs = (1...8).map { "<p>Paragraph \($0) of the cluttered article, the part worth reading.</p>" }
            let body = "<div id=\"promo-box\">Big Promo Box</div><aside class=\"sidebar-ad\">Sidebar Ad</aside>"
                + "<main><h1>Cluttered Page</h1>" + paragraphs.joined() + "</main>"
            return ("200 OK", styled("Cluttered Page", css, body))
        case "/article":
            let paragraphs = (1...12).map {
                "<p>Paragraph \($0) of the article. Reading on a phone should feel calm: the text sets the pace, the "
                    + "margins give it room, and nothing moves unless you ask it to. A reader view keeps the words and "
                    + "drops everything around them, so a long piece reads like a page in a good book.</p>"
            }
            let body = "<header><nav><a href=\"/a\">Home</a> · <a href=\"/b\">Archive</a></nav></header>"
                + "<article><h1>The Quiet Page</h1><p class=\"byline\">By Plain Tester</p>"
                + paragraphs.joined() + "<p>Next, <a href=\"/b\">read page B</a>.</p></article>"
                + "<footer><p>Footer links and other chrome.</p></footer>"
            return ("200 OK", html("The Quiet Page", body))
        case "/french":
            let body = """
                <h1>Le marché du samedi</h1>
                <p>Chaque samedi matin, la place du village se remplit d'étals colorés.</p>
                <p>Les producteurs locaux vendent des fruits, des légumes et du fromage. <a href="/b">Lire la suite</a></p>
                <h2>Les horaires</h2>
                <p>Le marché ouvre à huit heures et ferme à midi.</p>
                <p>Venez tôt pour trouver le meilleur pain de la région.</p>
                """
            return ("200 OK", html("Le marché", body).replacingOccurrences(of: "<html>", with: "<html lang=\"fr\">"))
        case "/order":
            // A shop's order page with a UPS tracking code: the page menu's Save Package.
            let body = "<h1>Your order</h1><p>Order 4417-2209 has shipped.</p>"
                + "<p>Carrier: UPS. Tracking number: <b>1Z999AA10123456784</b></p><p>Thanks for shopping.</p>"
            return ("200 OK", html("Your order", body))
        case "/french-article":
            // Readerable and foreign at once: the page menu's tallest page state (Show Reader and
            // Translate Page both apply).
            let paragraphs = (1...12).map {
                "<p>Paragraphe \($0) de l'article. Lire sur un téléphone devrait être calme : le texte donne le "
                    + "rythme, les marges lui laissent de la place, et rien ne bouge sauf si vous le demandez. "
                    + "Une vue de lecture garde les mots et retire tout le reste autour d'eux.</p>"
            }
            let body = "<header><nav><a href=\"/a\">Accueil</a> · <a href=\"/b\">Archives</a></nav></header>"
                + "<article><h1>La page tranquille</h1><p class=\"byline\">Par Plain</p>"
                + paragraphs.joined() + "</article><footer><p>Liens de pied de page.</p></footer>"
            return ("200 OK", html("La page tranquille", body).replacingOccurrences(of: "<html>", with: "<html lang=\"fr\">"))
        case "/consent":
            let body = """
                <h1 id="state">Cookies not answered</h1><p>Fresh bread, every morning.</p>
                <div id="onetrust-consent-sdk"><div id="onetrust-banner-sdk" style="position:fixed;left:0;right:0;bottom:0;
                  padding:20px;background:#fff;border-top:1px solid #ccc;font-size:17px">
                  <p>We use cookies to improve your experience and for marketing.</p>
                  <button id="onetrust-accept-btn-handler">Accept All</button>
                  <button id="onetrust-reject-all-handler">Reject All</button>
                </div></div>
                <script>
                  const answer = (text) => { document.getElementById('state').textContent = 'Cookies ' + text;
                    document.getElementById('onetrust-banner-sdk').style.display = 'none'; };
                  document.getElementById('onetrust-reject-all-handler').onclick = () => answer('rejected');
                  document.getElementById('onetrust-accept-btn-handler').onclick = () => answer('accepted');
                </script>
                """
            return ("200 OK", html("Plain Bakery", body))
        case "/paint-start":
            // The tap: the link's touchend (the finger lifting), or its click when no touch came.
            // Its time rides in the link's address (and in sessionStorage, a second way), so the
            // next page has it whatever the browser does with a tab's storage.
            let script = "<script>sessionStorage.removeItem('plainTap'); let tapped = 0;"
                + "const go = document.getElementById('go');"
                + "const mark = () => { if (tapped) return; tapped = performance.timeOrigin + performance.now();"
                + " go.href = '/paint-target?tap=' + tapped; sessionStorage.setItem('plainTap', String(tapped)); };"
                + "go.addEventListener('touchend', mark, { passive: true }); go.addEventListener('click', mark);</script>"
            let link = "<a id=\"go\" href=\"/paint-target\" style=\"display:block;font-size:32px;padding:48px 0\">Open Paint Target</a>"
            return ("200 OK", html("Plain Paint Start", "<h1>Paint Start</h1>" + link + script))
        case "/paint-target":
            // First contentful paint, from the tap noted on the start page. Without Paint Timing,
            // the second animation frame after this script stands in ("raf"). The last word is
            // the tap's own time, so each report reads differently from the one before.
            let script = "<script>const tap = Number(new URLSearchParams(location.search).get('tap')"
                + " || sessionStorage.getItem('plainTap') || 0);"
                + "sessionStorage.removeItem('plainTap'); let done = false;"
                + "const show = (t, how) => { if (done) return; done = true; document.getElementById('paint').textContent ="
                + " tap ? `Paint ${(t - tap).toFixed(1)} ${how} ${Math.round(tap) % 1000000}` : 'Paint none'; };"
                + "let raf = 0; requestAnimationFrame(() => requestAnimationFrame(() => { raf = performance.timeOrigin + performance.now(); }));"
                + "try { new PerformanceObserver((list) => { for (const e of list.getEntries()) {"
                + " if (e.name === 'first-contentful-paint') show(performance.timeOrigin + e.startTime, 'fcp'); } })"
                + ".observe({ type: 'paint', buffered: true }); } catch (e) {}"
                + "setTimeout(() => { if (raf) show(raf, 'raf'); }, 1000);</script>"
            let body = "<h1>Paint Target</h1><p id=\"paint\">Paint pending</p>"
                + "<p><a id=\"back\" href=\"/paint-start\" style=\"display:block;font-size:32px;padding:48px 0\">Back to Paint Start</a></p>"
            return ("200 OK", html("Plain Paint Target", body + script))
        case "/audio-tail":
            // The clip, looping until the page leaves the screen, then its last four seconds: it ends
            // while the app is away, however long the app took to leave.
            let script = "<script>const a = document.getElementById('a');"
                + "a.onplaying = () => document.getElementById('state').textContent = 'Audio playing';"
                + "a.onended = () => document.getElementById('state').textContent = 'Audio ended';"
                + "document.addEventListener('visibilitychange', () => {"
                + " if (document.hidden) { a.loop = false; a.currentTime = 56; } });</script>"
            let body = "<h1 id=\"state\">Audio ready</h1><audio id=\"a\" src=\"/media-clip.mp4\" loop preload=\"auto\"></audio>"
                + "<p><button style=\"font-size:20px;padding:10px 16px\" onclick=\"a.play()\">Play Audio</button></p>"
            return ("200 OK", html("Plain Audio Tail", body + script))
        case "/audio":
            // A looping tone (the clip's sound) that keeps playing after the app leaves (Plain has
            // the audio background mode); the heading says whether it plays.
            let script = "<script>const a = document.getElementById('a');"
                + "a.onplaying = () => document.getElementById('state').textContent = 'Audio playing';"
                + "a.onpause = () => document.getElementById('state').textContent = 'Audio paused';</script>"
            let body = "<h1 id=\"state\">Audio ready</h1><audio id=\"a\" src=\"/media-clip.mp4\" loop preload=\"auto\"></audio>"
                + "<p><button style=\"font-size:20px;padding:10px 16px\" onclick=\"a.play()\">Play Audio</button>"
                + " <button style=\"font-size:20px;padding:10px 16px\" onclick=\"a.pause()\">Pause Audio</button></p>"
            return ("200 OK", html("Plain Audio", body + script))
        case "/video":
            return ("200 OK", mediaPage("Video", video: """
                <video id="v" src="/media-clip.mp4" controls playsinline preload="auto" style="width:100%;display:block"></video>
                """))
        case "/video-bare":
            return ("200 OK", mediaPage("Bare Video", video: """
                <video id="v" src="/media-clip.mp4" preload="auto" style="width:100%;display:block"></video>
                """))
        case "/custom-player":
            return ("200 OK", mediaPage("Custom Player", video: """
                <video id="v" src="/media-clip.mp4" playsinline preload="auto" style="width:100%;display:block"></video>
                """, wrapped: true))
        case "/site-player":
            return ("200 OK", mediaPage("Site Player", video: """
                <video id="v" src="/media-clip.mp4" playsinline preload="auto" style="width:100%;display:block"></video>
                """, wrapped: true, desktopPlayer: !userAgent.contains("Mobile")))
        case "/autoplay":
            return ("200 OK", mediaPage("Autoplay", video: """
                <video id="v" src="/media-clip.mp4" muted autoplay loop playsinline style="width:100%;display:block"
                onpause="document.getElementById('paused').textContent = 'Paused once'"></video>
                """, autoplay: true, top: "<p id=\"paused\">Never paused</p>"))
        case "/big":
            return ("200 OK", Self.bigPage)
        case "/slow", "/held", "/held-dropped", "/held-later":
            return ("200 OK", html("Plain Slow", "<h1>Slow Page</h1>"))
        case "/held-style":
            return ("200 OK", html("Plain Styled", "<link rel=\"stylesheet\" href=\"/held-sheet.css\"><h1>Styled Page</h1>"))
        case "/held-link":
            return ("200 OK", html("Plain Held Link", """
                <h1>Held Link</h1><p><a href="/held">Go to the slow page</a></p>
                <p><a href="#" onclick="window.open('').document.write('<title>Written</title><h1>Written Page</h1>'); return false">Write a page</a></p>
                <p><a href="#" onclick="window.open('/held'); return false">Open a slow window</a></p>
                """))
        case "/camera":
            return ("200 OK", html("Plain Camera", """
                <h1 id="state">Calling</h1>
                <script>
                const state = (text) => { document.getElementById('state').textContent = text; };
                try {
                  navigator.mediaDevices.getUserMedia({ video: true, audio: true })
                    .then(() => state('Camera allowed'), () => state('Camera denied'));
                } catch (e) { state('Camera denied'); }
                </script>
                """))
        case "/photo":
            return ("200 OK", html("Plain Photo", """
                <h1>Photo</h1>
                <a href="/a"><img src="/sunset.svg" alt="Sunset" style="width:100%;height:260px;border-radius:8px"></a>
                """))
        case "/framed-photo":
            return ("200 OK", html("Plain Framed Photo", """
                <h1>Framed Photo</h1>
                <iframe src="/photo-frame" title="Photo frame" style="width:100%;height:300px;border:0"></iframe>
                """))
        case "/photo-frame":
            return ("200 OK", html("Plain Photo Frame", """
                <a href="/a"><img src="/sunset.svg" alt="Framed sunset" style="width:100%;height:260px"></a>
                """))
        case "/photo-decoy":
            // After each real press, the page dispatches a press of its own on the heading, which
            // would move the pressed element off the image if dispatched presses counted.
            return ("200 OK", html("Plain Photo Decoy", """
                <h1 id="title">Photo Decoy</h1>
                <a href="/a"><img src="/sunset.svg" alt="Decoy sunset" style="width:100%;height:260px;border-radius:8px"></a>
                <script>
                addEventListener('pointerdown', (event) => {
                  if (!event.isTrusted) return;
                  setTimeout(() => document.getElementById('title')
                    .dispatchEvent(new PointerEvent('pointerdown', { bubbles: true })), 50);
                }, true);
                </script>
                """))
        case "/sunset.svg":
            return ("200 OK", """
                <svg xmlns="http://www.w3.org/2000/svg" width="300" height="200"><rect width="300" height="200" fill="#ff9a3c"/>\
                <circle cx="220" cy="70" r="30" fill="#fff3b0"/></svg>
                """)
        case "/location":
            return ("200 OK", html("Plain Location", """
                <h1 id="state">Asking</h1>
                <script>
                navigator.geolocation.getCurrentPosition(
                  () => { document.getElementById('state').textContent = 'Location allowed'; },
                  () => { document.getElementById('state').textContent = 'Location denied'; });
                </script>
                """))
        case "/framed-location":
            return ("200 OK", html("Plain Framed Location", """
                <h1>Framed Location</h1>
                <iframe src="/location-frame" title="Location frame" style="width:100%;height:200px;border:0"></iframe>
                """))
        case "/location-frame":
            return ("200 OK", html("Plain Location Frame", """
                <p id="state">Frame ready</p>
                <p><button style="font-size:22px;padding:12px 20px" onclick="
                  navigator.geolocation.getCurrentPosition(
                    () => { document.getElementById('state').textContent = 'Frame allowed'; },
                    () => { document.getElementById('state').textContent = 'Frame denied'; });
                ">Find Me</button></p>
                """))
        case "/login":
            return ("200 OK", html("Plain Login", """
                <h1>Sign In</h1>
                <form method="post" action="/a">
                  <p><input id="user" name="username" type="email" autocomplete="username" placeholder="Email"
                    style="font-size:20px;width:90%"></p>
                  <p><input id="pass" name="password" type="password" autocomplete="current-password"
                    placeholder="Password" style="font-size:20px;width:90%"></p>
                  <p><button style="font-size:20px">Sign In</button></p>
                </form>
                """))
        case "/cookie":
            // A site login stand-in: `?set` signs in with a cookie; the heading says whether this
            // website data store has it (profiles keep theirs apart).
            return ("200 OK", html("Plain Cookie", """
                <h1 id="state">Checking</h1>
                <script>
                if (location.search.includes('set')) document.cookie = 'plain=1; max-age=3600; path=/';
                document.getElementById('state').textContent = document.cookie.includes('plain=1') ? 'Signed In' : 'Signed Out';
                </script>
                """))
        case "/passkey":
            return ("200 OK", html("Plain Passkey", """
                <h1 id="state">Passkey</h1>
                <p><button id="go" style="font-size:22px;padding:12px 20px" onclick="
                  navigator.credentials.get({ publicKey: { challenge: new Uint8Array(32), timeout: 5000 } })
                    .then(() => { document.getElementById('state').textContent = 'Signed in'; })
                    .catch(e => { document.getElementById('state').textContent = 'Passkey ' + e.name; });
                ">Sign In with a Passkey</button></p>
                """))
        default:
            return ("404 Not Found", html("Not Found", "<h1>Not Found</h1>"))
        }
    }

    /// `/big`: WebEngineTests' `DarkPagesTests.bigPage`, built once.
    private static let bigPage: String = {
        let picture = "data:image/svg+xml;utf8,<svg xmlns='http://www.w3.org/2000/svg' width='10' height='10'>"
            + "<rect width='10' height='10' fill='%2300aa00'/></svg>"
        var rules = ""
        for i in 0..<4_000 { rules += ".c\(i){color:#\(String(format: "%03x", i % 4096));margin:\(i % 7)px}\n" }
        var body = "<h1>Big Page</h1>"
        for i in 0..<3_000 {
            body += "<p class=c\(i % 4_000)>Paragraph \(i) with <a href='#\(i)'>a link</a> and some text to wrap.</p>"
            if i % 10 == 0 { body += "<div class=hero style='height:20px'></div>" }
        }
        return """
            <!doctype html><html><head><meta charset="utf-8">\
            <meta name="viewport" content="width=device-width, initial-scale=1"><title>Plain Big Page</title>\
            <style>body{background:#fff;color:#222} .hero{background-image:url("\(picture)")}
            \(rules)</style></head><body>\(body)</body></html>
            """
    }()

    /// A post's embed that says its own height, as the platform's does: a picture, a caption and a
    /// last line that links to the post. `SHORT...` ends mid-screen, the others run past it. X's
    /// (`Dark post`) is dark; the others are white, as Instagram's is in both looks.
    private func embeddedPost(_ id: String, platform: String) -> String {
        let isShort = id.hasPrefix("SHORT"), isX = platform == "x"
        let ground = isX ? "#000;color:#fff" : "#fff;color:#000"
        let caption = (1...(isShort ? 1 : 14)).map { "<p>Line \($0) of the caption of post \(id), long enough to wrap on a phone.</p>" }.joined()
        let post = isX ? "/post/x.com/plain/status/\(id)" : "/post/www.\(platform).com/p/\(id)/"
        let message = isX ? "{'twttr.embed': {method: 'twttr.private.resize', params: [{height: h}]}}" : "{type: 'MEASURE', details: {height: h}}"
        return styled(
            "Embed \(id)",
            "html,body{margin:0;background:\(ground)}#picture{height:\(isShort ? 120 : 420)px;background:#d63}p,a{display:block;margin:0;padding:10px 16px}a{color:#46f}",
            "<div id=\"picture\"></div>\(caption)<a href=\"\(post)\" target=\"_top\">Last line of \(id)</a>"
                + "<script>addEventListener('load', () => { const h = document.body.offsetHeight; parent.postMessage(JSON.stringify(\(message)), '*'); });</script>"
        )
    }

    /// A video's embed: a player that fills its frame, edged in yellow, its controls on the last row.
    private func embeddedPlayer(_ id: String) -> String {
        styled(
            "Player \(id)",
            "html,body{margin:0;background:#000;color:#fff}#player{box-sizing:border-box;height:100vh;border:3px solid #fc0;background:#143;display:flex;align-items:flex-end}"
                + "button{font:17px -apple-system;width:100%;height:44px;background:#000;color:#fff;border:0}",
            "<div id=\"player\"><button>Player controls</button></div>"
        )
    }

    private func styled(_ title: String, _ css: String, _ body: String, head: String = "") -> String {
        """
        <!doctype html><html><head><meta charset="utf-8">\
        <meta name="viewport" content="width=device-width, initial-scale=1">\(head)\
        <title>\(title)</title><style>body{font:17px -apple-system;line-height:1.5}\(css)</style>\
        </head><body>\(body)</body></html>
        """
    }

    static let checkoutCSS = "html{background:#f6f5f1}body{font:17px -apple-system;margin:0;color:#1d1d1f}"
        + "main{max-width:520px;margin:0 auto;padding:20px}h1{font:700 26px -apple-system;margin:8px 0 16px}"
        + "h2{font:600 15px -apple-system;margin:24px 0 8px;color:#6e6e73;text-transform:uppercase;letter-spacing:.04em}"
        + "label{display:block;font:13px -apple-system;color:#6e6e73;margin:12px 0 4px}"
        + "input,select{box-sizing:border-box;width:100%;font:17px -apple-system;padding:12px;border:1px solid #c7c7cc;"
        + "border-radius:10px;background:#fff;color:#1d1d1f;-webkit-appearance:none}"
        + ".row{display:flex;gap:10px}.row>div{flex:1;min-width:0}"
        + "button{width:100%;margin:24px 0;padding:14px;font:600 17px -apple-system;color:#fff;background:#1d1d1f;border:0;border-radius:12px}"

    static func checkoutPage(cardOnly: Bool) -> String {
        let contact = """
            <h2>Contact</h2>
            <label for="email">Email</label><input id="email" name="email" type="email" autocomplete="email">
            <h2>Shipping</h2>
            <div class="row"><div><label for="first">First name</label><input id="first" name="firstName" autocomplete="given-name"></div>
            <div><label for="last">Last name</label><input id="last" name="lastName" autocomplete="family-name"></div></div>
            <label for="street">Address</label><input id="street" name="address1" autocomplete="address-line1">
            <label for="apt">Apartment, suite (optional)</label><input id="apt" name="address2" autocomplete="address-line2">
            <label for="city">City</label><input id="city" name="city" autocomplete="address-level2">
            <div class="row"><div><label for="state">State</label><select id="state" name="zone" autocomplete="address-level1">
            <option value="">Select</option><option value="AZ">Arizona</option><option value="CA">California</option><option value="NY">New York</option></select></div>
            <div><label for="zip">ZIP code</label><input id="zip" name="postalCode" autocomplete="postal-code" inputmode="numeric"></div></div>
            <label for="phone">Phone</label><input id="phone" name="phone" type="tel" autocomplete="tel">
            """
        let card = """
            <h2>Payment</h2>
            <label for="number">Card number</label><input id="number" name="cardnumber" autocomplete="cc-number" inputmode="numeric" placeholder="1234 1234 1234 1234">
            <div class="row"><div><label for="exp">Expiry</label><input id="exp" name="exp-date" autocomplete="cc-exp" inputmode="numeric" placeholder="MM / YY"></div>
            <div><label for="cvc">Security code</label><input id="cvc" name="cvc" autocomplete="cc-csc" inputmode="numeric" placeholder="CVC"></div></div>
            <label for="holder">Name on card</label><input id="holder" name="ccname" autocomplete="cc-name">
            """
        let title = cardOnly ? "" : "<h1>Checkout</h1>"
        return "<main>\(title)<form method=\"get\" action=\"/checkout-done\">\(cardOnly ? "" : contact)\(card)"
            + "<button id=\"pay\">Pay $42.00</button></form></main>"
    }

    private func html(_ title: String, _ body: String) -> String {
        """
        <!doctype html><html><head><meta charset="utf-8">\
        <meta name="viewport" content="width=device-width, initial-scale=1">\
        <title>\(title)</title>\
        <style>body{font:17px -apple-system;margin:20px;line-height:1.5}a{font-size:20px}</style>\
        </head><body>\(body)</body></html>
        """
    }
}
