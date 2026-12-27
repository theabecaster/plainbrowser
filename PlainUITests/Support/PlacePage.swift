/// `/place/<kind>`: long pages that measure the reader's place through a change of the window's
/// size (`ReadingPlaceTests`): `text` (long paragraphs that reflow), `short` (the same, 16 of them),
/// `images` (pictures as wide as the page between short paragraphs) and `columns` (a site whose
/// layout is another one at 700 pt).
///
/// After each scroll of the reader's, the page notes the first whole line below its top edge: the
/// letter that line starts with, and how far below the edge the line is. After every change of its
/// size, once it rests, it tells the server where that letter's line is now (`TestServer.places`),
/// with every frame that differed from the one before since the change began, so a jump or a second correction shows.
enum PlacePage {
    static func body(_ kind: String) -> String {
        let sentence = "Reading on a phone should feel calm: the text sets the pace, the margins give it room, and nothing moves unless you ask it to. "
        let paragraphs = (1...(kind == "short" ? 16 : 70)).map { n in
            "<p>Paragraph \(n). " + String(repeating: sentence, count: ["text", "short"].contains(kind) ? 1 + n % 4 : 1) + "</p>"
        }
        switch kind {
        case "images":
            let picture = "<img width=\"1200\" height=\"700\" alt=\"\" src=\"data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='1200' height='700'%3E%3Crect width='1200' height='700' fill='%23C9D8F0'/%3E%3C/svg%3E\">"
            return "<style>img{width:100%;height:auto;display:block}</style>"
                + paragraphs.enumerated().map { $0.offset % 3 == 2 ? $0.element + picture : $0.element }.joined()
        case "columns":
            let style = "<style>nav{padding:12px;background:#EEF1F6}@media(min-width:700px){nav{float:left;width:220px;height:900px}"
                + "main{margin-left:270px;font-size:19px}}</style>"
            return style + "<nav>" + (1...8).map { "<div>Section \($0)</div>" }.joined() + "</nav><main>" + paragraphs.joined() + "</main>"
        default:
            return paragraphs.joined()
        }
    }

    static let script = """
        <div id="edge" role="img" aria-label="Place edge" style="position:fixed;top:0;left:0;width:20px;height:1px"></div>
        <script>
        (() => {
        let mark = null, touched = false, rest = 0, frames = [], sampling = 0, began = 0;
        const send = (kind) => {
          const now = place();
          fetch('/place-note?' + encodeURIComponent(JSON.stringify({
            kind, width: innerWidth, height: innerHeight, scroll: scrollY, range: document.documentElement.scrollHeight - innerHeight,
            line: now, text: mark ? mark.node.textContent.slice(mark.offset, mark.offset + 24) : '',
            frames: frames.map((f) => f.map((v) => Math.round(v * 10) / 10)) })));
        };
        const rectAt = (node, offset) => {
          const range = document.createRange();
          range.setStart(node, offset); range.setEnd(node, offset + 1);
          return range.getBoundingClientRect();
        };
        // How far the marked letter's line is below the page's top edge.
        const place = () => mark ? rectAt(mark.node, mark.offset).top : null;
        const note = () => {
          mark = null;
          for (const p of document.querySelectorAll('p')) {
            if (p.getBoundingClientRect().bottom < 0) continue;
            const node = p.firstChild;
            for (let i = 0; i < node.length; i++) {
              if (rectAt(node, i).top >= 0) { mark = { node, offset: i }; return; }
            }
          }
        };
        const sample = () => {
          const now = [performance.now() - began, innerWidth, innerHeight, scrollY, place()];
          const last = frames[frames.length - 1];
          if (!last || now.some((value, i) => i > 0 && value !== last[i])) frames.push(now);
          if (performance.now() < sampling) requestAnimationFrame(sample); else sampling = 0;
        };
        const settle = (kind) => { clearTimeout(rest); rest = setTimeout(() => {
          if (kind === 'read') { note(); frames = []; }
          send(kind);
        }, kind === 'read' ? 700 : 1500); };
        addEventListener('touchstart', () => { touched = true; }, { passive: true });
        addEventListener('scroll', () => { if (touched) settle('read'); });
        let width = innerWidth;
        addEventListener('resize', () => {
          // The bar's rest changes the height alone while the reader scrolls: no change of size.
          if (innerWidth === width && !sampling) return;
          width = innerWidth;
          touched = false;
          if (!sampling) { frames = []; began = performance.now(); sampling = began + 1400; sample(); }
          settle('resize');
        });
        })();
        </script>
        """
}
