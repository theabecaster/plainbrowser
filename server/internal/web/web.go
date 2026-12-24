// Package web serves Plain's few web routes on the apex host
// (docs/research/share-plain.md §4): /get, /get/go, /get.png, /join,
// /@<handle>, /c (a shared comment, site-comments §9), /support, /site (what
// a site claim's DNS record does, site-claim-design §4), /privacy, /terms
// (legal.go), the email's mark and the association file. They are constants served from memory: no database, no disk,
// no cookie. Only the route name is ever logged.
package web

import (
	"bytes"
	"crypto/sha256"
	_ "embed"
	"encoding/base64"
	"encoding/json"
	"html/template"
	"log/slog"
	"net/http"
	"net/netip"
	"net/url"
	"strings"
	"sync"
	"time"

	"plainbrowser.com/server/internal/handles"
	"plainbrowser.com/server/internal/httpx"
	"plainbrowser.com/server/internal/ratelimit"
)

//go:embed get.png
var getPNG []byte

// markPNG is Plain's mark at 56 pt @2x, for the sign-in email's header
// (auth §4A): served from the web host so the email loads nothing else.
// To change the mark, replace mark@2x.png (112×112 PNG); nothing else
// refers to its bytes.
//
//go:embed mark@2x.png
var markPNG []byte

// Config is the web host's configuration, read at start.
type Config struct {
	// Host is the web host's name, used in og:url and og:image.
	Host string
	// Target is GET_PLAIN_URL, unvalidated.
	Target string
	// Auto is GET_PLAIN_AUTO: the page moves on at once (meta refresh 0).
	// Off, it keeps only its visible button.
	Auto bool
	// Scheme is the environment's app URL scheme: "plainbrowser" in prod,
	// Plain Dev's own scheme in dev, so a dev link never opens the
	// TestFlight app.
	Scheme string
	// SupportEmail is the published contact on /support (moderation 11).
	// Empty or not a plain address: the route answers 404.
	SupportEmail string
	// AASAApps are the app identifiers ("<TEAM_ID>.<bundle id>") of the
	// app and its Share extension, for
	// /.well-known/apple-app-site-association (auth §3). Empty: 404.
	AASAApps []string
	// TeamProcessor and TeamRetentionDays fill the privacy policy's
	// "{PROVIDER}" and "{N}" (Plain Team's AI processor and how many days it
	// keeps what it gets; config Team, required with a Plain Team). Empty on
	// a server with no Plain Team: the page then says it in general words.
	TeamProcessor     string
	TeamRetentionDays int
	// RateKey keys the HMAC of source addresses (auth §11).
	RateKey []byte
	Now     func() time.Time
	Log     *slog.Logger
}

// ValidTarget checks GET_PLAIN_URL: https; a host exactly
// testflight.apple.com or apps.apple.com; no port, userinfo or fragment;
// no control or space characters; at most 512 bytes. It returns the URL
// re-serialised.
func ValidTarget(raw string) (string, bool) {
	if raw == "" || len(raw) > 512 {
		return "", false
	}
	for i := 0; i < len(raw); i++ {
		if c := raw[i]; c <= ' ' || c == 0x7f || c >= 0x80 {
			return "", false
		}
	}
	u, err := url.Parse(raw)
	if err != nil || u.Scheme != "https" || u.User != nil || u.Fragment != "" || u.Opaque != "" ||
		strings.Contains(raw, "#") {
		return "", false
	}
	if u.Host != "testflight.apple.com" && u.Host != "apps.apple.com" {
		return "", false // u.Host holds any port, so a port fails here too
	}
	return u.String(), true
}

const pageStyle = `html{background:#FFF6E6;color:#121552;font:17px/1.4 ui-serif,"New York",Georgia,serif}` +
	`main{max-width:22rem;margin:18vh auto 0;padding:0 1.5rem;text-align:center}` +
	`h1{font-size:2.25rem;margin:0 0 1.5rem}` +
	`p{margin:1.25rem 0}` +
	`a{display:block;margin:.75rem 0;padding:.9rem 1rem;border-radius:.9rem;background:#2973FF;color:#fff;` +
	`font:600 17px/1.2 system-ui,-apple-system,sans-serif;text-decoration:none}` +
	`[hidden]{display:none}`

// pageScript builds the Open in Plain link from the fragment. It reads
// location.hash, never makes a request, and does nothing else. On /join
// the fragment is an invite code, normalised by auth §6.3's rules; on
// /@handle it may carry k=<22 base64url characters>; on /c it is a shared
// comment's <host>/<id> (site-comments §9), handed to the app whole inside
// the open command's url, which the app checks with its own rules.
const pageScript = `(function(){` +
	`var m=document.getElementById("m"),o=document.getElementById("o"),t=document.getElementById("t");` +
	`if(!m||!o||!t)return;` +
	`var s=m.getAttribute("data-s"),h=m.getAttribute("data-h"),f=location.hash.slice(1),i,c,n,r="";` +
	`if(m.getAttribute("data-c")){` +
	`if(/^[a-z0-9.-]{1,253}\/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/.test(f)){` +
	`o.setAttribute("href",s+"://open?url="+encodeURIComponent("https://plainbrowser.com/c#"+f));o.removeAttribute("hidden")}` +
	`else{o.parentNode.removeChild(o);t.textContent="This link is incomplete."}return}` +
	`if(h){` +
	`if(/^k=[A-Za-z0-9_-]{22}$/.test(f))r="#"+f;` +
	`o.setAttribute("href",s+"://add/"+h+r);o.removeAttribute("hidden");return}` +
	`for(i=0;i<f.length;i++){c=f.charAt(i);n=f.charCodeAt(i);` +
	`if(c===" "||c==="-")continue;` +
	`if(n>96&&n<123)c=String.fromCharCode(n-32);` +
	`if(c==="I"||c==="L")c="1";else if(c==="O")c="0";` +
	`if("0123456789ABCDEFGHJKMNPQRSTVWXYZ".indexOf(c)<0||r.length>=12){r="";break}` +
	`r+=c}` +
	`if(r.length===12){o.setAttribute("href",s+"://join#"+r);o.removeAttribute("hidden")}` +
	`else{o.parentNode.removeChild(o);t.textContent="This invite link is incomplete."}` +
	`})();`

// Script returns the page script (for the JS test harness).
func Script() string { return pageScript }

var pageTemplate = template.Must(template.New("page").Parse(`<!doctype html>
<html lang="{{.Lang}}">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Plain</title>
<meta name="description" content="{{.Description}}">
<meta property="og:type" content="website">
<meta property="og:site_name" content="Plain">
<meta property="og:title" content="Plain">
<meta property="og:description" content="{{.Description}}">
<meta property="og:url" content="https://{{.Host}}{{.Path}}">
<meta property="og:image" content="https://{{.Host}}/get.png">
<meta property="og:image:width" content="1200">
<meta property="og:image:height" content="630">
<link rel="apple-touch-icon" href="/get.png">
{{if .Refresh}}<meta http-equiv="refresh" content="0; url=/get/go">
{{end}}<style>{{.Style}}</style>
</head>
<body><main id="m"{{if .Open}} data-s="{{.Scheme}}"{{if .Handle}} data-h="{{.Handle}}"{{end}}{{if .Comment}} data-c="1"{{end}}{{end}}><h1>{{.Heading}}</h1>{{if .Lead}}<p>{{.Lead}}</p>{{end}}{{.Body}}{{if .Unavailable}}{{if ne .Lang "es"}}<p>Plain isn't available yet.</p>{{end}}{{else}}{{if .Link}}<a href="/get/go">{{if eq .Lang "es"}}Obtener Plain{{else}}Get Plain{{end}}</a>{{end}}{{end}}{{if .Email}}<p>Questions, reports and appeals: {{.Email}}</p>{{if .SiteLineES}}<p lang="es">¿Tienes un sitio? <a href="/site?lang=es">Administra sus comentarios en Plain</a></p>{{else}}<p>Own a site? <a href="/site">Manage its comments in Plain</a></p>{{end}}{{end}}{{if .Open}}<p id="t">{{if .Then}}{{.Then}}{{else}}Then come back here and tap Open in Plain.{{end}}</p><a id="o" hidden>Open in Plain</a>{{end}}</main>{{if .Open}}<script>{{.Script}}</script>{{end}}</body>
</html>
`))

type pageData struct {
	Lang        string // "" is "en"
	SiteLineES  bool   // /support?lang=es: its line about /site in Spanish
	Description string
	Host        string
	Path        string // for og:url; never holds a handle or a code
	Refresh     bool
	Link        bool
	Unavailable bool
	Open        bool
	Scheme      string
	Handle      string
	Comment     bool
	Email       template.HTML // the support link, kept from Cloudflare's email obfuscation (supportLink)
	Heading     string
	Lead        string        // one line under the heading (a /@handle page: what the link is for)
	Body        template.HTML // /site's own paragraphs (siteText)
	Then        string        // the line between the buttons, when the page's own differs
	Style       template.CSS
	Script      template.JS
}

// supportLink is the mailto link on /support, inside Cloudflare's email_off markers. The zone's
// Email Obfuscation would otherwise rewrite it to "[email protected]" plus a decoding script
// that this page's CSP (no script-src) blocks, leaving neither address nor working link.
// html/template drops comments from template text, so the markers are added here; the address
// is already checked to be a plain one (no quotes, brackets or spaces), and escaped anyway.
func supportLink(email string) template.HTML {
	e := template.HTMLEscapeString(email)
	return template.HTML(`<!--email_off--><a href="mailto:` + e + `">` + e + `</a><!--/email_off-->`)
}

// siteText is /site: for the person who is asked to add a site claim's DNS
// record (docs/research/site-claim-design.md §4). It looks nothing up, takes
// no parameter and says nothing about who asked. The words are the owner's
// (approved 2026-12-22).
const siteText = `<p>People who use Plain can comment on any website. If the site is yours, you can manage its comments.</p>` +
	`<p><strong>What the record does.</strong> It is one TXT record at your domain. It tells Plain that the person who sent it to you may manage the site's comments: hide a comment, pin one, slow the thread or turn it off. It changes nothing else about your site or your email.</p>` +
	`<p><strong>Add it only if you know who sent it.</strong></p>` +
	`<p><strong>To take it back,</strong> delete the record. Plain checks it every day, and stops the person's control when it is gone.</p>`

// siteTextES is siteText in Spanish, for ?lang=es (owner, 2026-12-24).
const siteTextES = `<p>Las personas que usan Plain pueden comentar en cualquier sitio web. Si el sitio es tuyo, puedes administrar sus comentarios.</p>` +
	`<p><strong>Qué hace el registro.</strong> Es un registro TXT en tu dominio. Le dice a Plain que la persona que te lo envió puede administrar los comentarios del sitio: ocultar un comentario, anclar uno, poner la conversación en modo lento o desactivarla. No cambia nada más de tu sitio ni de tu correo.</p>` +
	`<p><strong>Agrégalo solo si sabes quién lo envió.</strong></p>` +
	`<p><strong>Para revocarlo,</strong> borra el registro. Plain lo revisa todos los días y le quita el control a esa persona cuando ya no está.</p>`

// Site is the rendered web host.
type Site struct {
	cfg       Config
	target    string // "" when GET_PLAIN_URL is unset or invalid
	get       []byte
	goPage    []byte // /get/go's answer without a target
	join      []byte
	comment   []byte
	site      []byte
	support   []byte // nil: no support address is configured
	siteES    []byte // /site and /support for ?lang=es
	supportES []byte
	privacy   []byte
	terms     []byte
	privacyES []byte // the Spanish courtesy translations, for ?lang=es (legal.go)
	termsES   []byte
	aasa      []byte
	cspPlain  string
	cspScript string
	cspDoc    string
	limiter   *limiter
}

func hashSource(s string) string {
	sum := sha256.Sum256([]byte(s))
	return "'sha256-" + base64.StdEncoding.EncodeToString(sum[:]) + "'"
}

// New renders the pages once. An unset or invalid target never stops the
// service: it logs get_url_invalid once and the pages say Plain isn't
// available yet.
func New(cfg Config) *Site {
	s := &Site{cfg: cfg, limiter: newLimiter(cfg.RateKey, cfg.Now)}
	if t, ok := ValidTarget(cfg.Target); ok {
		s.target = t
	} else if cfg.Log != nil {
		cfg.Log.Warn("get_url_invalid")
	}
	base := "default-src 'none'; img-src 'self'; style-src " + hashSource(pageStyle)
	tail := "; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
	s.cspPlain = base + tail
	s.cspScript = base + "; script-src " + hashSource(pageScript) + tail
	s.cspDoc = "default-src 'none'; img-src 'self'; style-src " + hashSource(docStyle) + tail
	s.privacy = renderDocPage("en", "Privacy Policy", "Privacy Policy for Plain.", fillPolicy(privacyText, cfg.TeamProcessor, cfg.TeamRetentionDays))
	s.terms = renderDocPage("en", "Terms of Use", "Terms of Use for Plain.", termsText)
	s.privacyES = renderDocPage("es", "Política de privacidad", "Política de privacidad de Plain.", fillPolicyES(privacyTextES, cfg.TeamProcessor, cfg.TeamRetentionDays))
	s.termsES = renderDocPage("es", "Términos de uso", "Términos de uso de Plain.", termsTextES)
	if len(cfg.AASAApps) > 0 {
		// Only webcredentials: no applinks section (auth §3).
		s.aasa, _ = json.Marshal(map[string]any{"webcredentials": map[string]any{"apps": cfg.AASAApps}})
	}
	s.get = s.render(pageData{Description: "A web browser for iPhone.", Path: "/get", Heading: "Plain",
		Refresh: cfg.Auto && s.target != "", Link: s.target != "", Unavailable: s.target == ""})
	s.goPage = s.get
	if supportAddress(cfg.SupportEmail) {
		// The published contact (moderation 11): the App Store support URL
		// and the address on the ban notice.
		d := pageData{Description: "Help with Plain.", Path: "/support", Heading: "Plain support",
			Link: false, Email: supportLink(cfg.SupportEmail)}
		s.support = s.render(d)
		d.SiteLineES = true
		s.supportES = s.render(d)
	}
	s.site = s.render(pageData{Description: "Manage your site's comments in Plain.", Path: "/site", Heading: "Manage your site's comments",
		Body: siteText, Link: s.target != "", Unavailable: s.target == ""})
	s.siteES = s.render(pageData{Lang: "es", Description: "Administra los comentarios de tu sitio", Path: "/site?lang=es",
		Heading: "Administra los comentarios de tu sitio", Body: siteTextES, Link: s.target != "", Unavailable: s.target == ""})
	// /c: one static page for every shared comment (site-comments §9). It
	// shows no comment; the host and the id stay in the fragment, which no
	// server or edge log sees.
	s.comment = s.render(pageData{Description: "A comment on Plain.", Path: "/c", Heading: "A comment on Plain",
		Link: s.target != "", Unavailable: s.target == "", Open: true, Comment: true})
	s.join = s.render(pageData{Description: "An invite to Messages.", Path: "/join", Heading: "You're invited to Plain.",
		Link: s.target != "", Unavailable: s.target == "", Open: true})
	return s
}

func (s *Site) render(d pageData) []byte {
	d.Host, d.Scheme = s.cfg.Host, s.cfg.Scheme
	if d.Lang == "" {
		d.Lang = "en"
	}
	d.Style, d.Script = template.CSS(pageStyle), template.JS(pageScript)
	var buf bytes.Buffer
	if err := pageTemplate.Execute(&buf, d); err != nil {
		panic(err) // constants only: a failure is a programming error
	}
	return buf.Bytes()
}

// Target returns the validated target's host, or "" (for plain-server
// status: "get_url: unset" or the host).
func (s *Site) TargetHost() string {
	if s.target == "" {
		return ""
	}
	u, _ := url.Parse(s.target)
	return u.Host
}

// Route names for the request log: the template, never the path.
const (
	routeGet     = "/get"
	routeGo      = "/get/go"
	routeImage   = "/get.png"
	routeMark    = "/brand/mark@2x.png"
	routeJoin    = "/join"
	routeComment = "/c"
	routeHandle  = "/@{handle}"
	routeAASA    = "/.well-known/apple-app-site-association"
	routeSupport = "/support"
	routeSite    = "/site"
	routeOther   = "web"
)

// ServeHTTP serves the web routes. It reads the path and the method only.
func (s *Site) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	path := r.URL.Path
	route := routeOther
	switch {
	case path == "/get" || path == "/get/":
		route = routeGet
	case path == "/get/go":
		route = routeGo
	case path == "/get.png":
		route = routeImage
	case path == routeMark:
		route = routeMark
	case path == "/join":
		route = routeJoin
	case path == "/c":
		route = routeComment
	case strings.HasPrefix(path, "/@"):
		route = routeHandle
	case path == routeAASA && s.aasa != nil:
		route = routeAASA
	case path == routeSupport && s.support != nil:
		route = routeSupport
	case path == routeSite:
		route = routeSite
	case path == routePrivacy:
		route = routePrivacy
	case path == routeTerms:
		route = routeTerms
	}
	r.Pattern = route // the request log's route
	h := w.Header()
	h.Set("Referrer-Policy", "no-referrer")
	h.Set("X-Content-Type-Options", "nosniff")
	if route == routeOther {
		w.WriteHeader(http.StatusNotFound)
		return
	}
	if !s.limiter.allow(httpx.ClientAddr(r)) {
		w.WriteHeader(http.StatusTooManyRequests)
		return
	}
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		h.Set("Allow", "GET, HEAD")
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	switch route {
	case routeGet:
		if path == "/get/" {
			h.Set("Location", "/get")
			w.WriteHeader(http.StatusPermanentRedirect)
			return
		}
		s.page(w, r, s.get, s.cspPlain, "public, max-age=300")
	case routeGo:
		if s.target == "" {
			// Never a redirect without a target, so a cached /get cannot loop.
			s.page(w, r, s.goPage, s.cspPlain, "no-store")
			return
		}
		h.Set("Location", s.target)
		h.Set("Cache-Control", "no-store")
		w.WriteHeader(http.StatusFound)
	case routeImage:
		h.Set("Content-Type", "image/png")
		h.Set("Cache-Control", "public, max-age=86400")
		s.write(w, r, getPNG)
	case routeMark:
		h.Set("Content-Type", "image/png")
		h.Set("Cache-Control", "public, max-age=604800")
		s.write(w, r, markPNG)
	case routeJoin:
		s.page(w, r, s.join, s.cspScript, "public, max-age=300")
	case routeComment:
		s.page(w, r, s.comment, s.cspScript, "public, max-age=300")
	case routeSupport:
		body := pickLanguage(w, r, s.support, s.supportES)
		if h.Get("Content-Language") == "es" {
			h.Set("Content-Language", "en, es") // only the line about /site has Spanish
		}
		s.page(w, r, body, s.cspPlain, "public, max-age=300")
	case routeSite:
		s.page(w, r, pickLanguage(w, r, s.site, s.siteES), s.cspPlain, "public, max-age=300")
	case routePrivacy:
		s.page(w, r, pickLanguage(w, r, s.privacy, s.privacyES), s.cspDoc, "public, max-age=300")
	case routeTerms:
		s.page(w, r, pickLanguage(w, r, s.terms, s.termsES), s.cspDoc, "public, max-age=300")
	case routeAASA:
		// Status 200, application/json, no redirect (auth §3).
		h.Set("Content-Type", "application/json")
		h.Set("Cache-Control", "public, max-age=300")
		s.write(w, r, s.aasa)
	case routeHandle:
		// Rules 1 to 3 only; the server never looks the handle up, so the
		// page is the same for taken and free handles.
		handle, ok := handles.Shape(path[2:])
		if !ok {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		// Add Friends' link (docs/research/add-friends-redesign.md §3.6): what it is for, never
		// that the person "wants" anything (a forwarded link says nothing of the sort).
		body := s.render(pageData{Description: "An invite to Messages.", Path: "/get", Heading: "@" + handle,
			Lead: "Message @" + handle + " on Plain.", Then: "Have Plain? Open it. New here? Get it, then come back to this page.",
			Link: s.target != "", Unavailable: s.target == "", Open: true, Handle: handle})
		s.page(w, r, body, s.cspScript, "public, max-age=300")
	}
}

func (s *Site) page(w http.ResponseWriter, r *http.Request, body []byte, csp, cache string) {
	h := w.Header()
	h.Set("Content-Type", "text/html; charset=utf-8")
	h.Set("Content-Security-Policy", csp)
	h.Set("Cache-Control", cache)
	s.write(w, r, body)
}

func (s *Site) write(w http.ResponseWriter, r *http.Request, body []byte) {
	w.Header().Set("Content-Length", itoa(len(body)))
	w.WriteHeader(http.StatusOK)
	if r.Method != http.MethodHead {
		_, _ = w.Write(body)
	}
}

func itoa(n int) string {
	if n == 0 {
		return "0"
	}
	var b [20]byte
	i := len(b)
	for n > 0 {
		i--
		b[i] = byte('0' + n%10)
		n /= 10
	}
	return string(b[i:])
}

// limiter is the per-process token bucket of share-plain §4.3: 120
// requests a minute per address, burst 60, keyed by the HMAC of the
// address (auth §11) so no raw address is held.
type limiter struct {
	key []byte
	now func() time.Time
	mu  sync.Mutex
	m   map[[32]byte]*bucket
	gc  time.Time
}

type bucket struct {
	tokens float64
	at     time.Time
}

const (
	bucketRate  = 120.0 / 60.0 // tokens per second
	bucketBurst = 60.0
)

func newLimiter(key []byte, now func() time.Time) *limiter {
	if now == nil {
		now = time.Now
	}
	return &limiter{key: key, now: now, m: map[[32]byte]*bucket{}}
}

func (l *limiter) allow(addr netip.Addr) bool {
	var k [32]byte
	copy(k[:], ratelimit.AddressKey(l.key, addr))
	now := l.now()
	l.mu.Lock()
	defer l.mu.Unlock()
	if now.Sub(l.gc) > time.Minute {
		// A full bucket holds no information: drop it.
		for key, b := range l.m {
			if now.Sub(b.at).Seconds()*bucketRate+b.tokens >= bucketBurst {
				delete(l.m, key)
			}
		}
		l.gc = now
	}
	b := l.m[k]
	if b == nil {
		b = &bucket{tokens: bucketBurst, at: now}
		l.m[k] = b
	}
	b.tokens += now.Sub(b.at).Seconds() * bucketRate
	if b.tokens > bucketBurst {
		b.tokens = bucketBurst
	}
	b.at = now
	if b.tokens < 1 {
		return false
	}
	b.tokens--
	return true
}

// supportAddress reports whether v is a plain mailbox address: one "@",
// no space, quote, angle bracket or control character, at most 254 bytes.
func supportAddress(v string) bool {
	if len(v) < 3 || len(v) > 254 || strings.Count(v, "@") != 1 || strings.HasPrefix(v, "@") || strings.HasSuffix(v, "@") {
		return false
	}
	for _, r := range v {
		if r <= ' ' || r >= 0x7f || strings.ContainsRune(`"'<>&?#,;:\/`, r) {
			return false
		}
	}
	return true
}
