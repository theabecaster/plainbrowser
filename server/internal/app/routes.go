package app

import (
	"bytes"
	_ "embed"
	"html/template"
	"net/http"
	"regexp"
	"strings"

	"plainbrowser.com/server/internal/httpx"
)

// routes builds the API mux. Every pattern names its method, so the log's
// route is the template and never the raw path.
func (a *App) routes() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/", httpx.NotFound)
	if a.cfg.GetURL != "" {
		mux.HandleFunc("GET /get", a.getPlain)
		mux.HandleFunc("GET /get/plain.png", a.getImage)
	}
	return mux
}

//go:embed static/plain.png
var plainImage []byte

// getPage is the body of GET /get. The share-design lane may refine the
// copy and the image; the contract is here: Plain's own Open Graph tags,
// so a link preview shows Plain and never the destination, and an
// immediate script-free redirect.
var getPage = template.Must(template.New("get").Parse(`<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>Plain</title>
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="description" content="A fast, native web browser for iPhone.">
<meta property="og:title" content="Plain">
<meta property="og:description" content="A fast, native web browser for iPhone.">
<meta property="og:type" content="website">
<meta property="og:image" content="{{.Image}}">
<meta name="twitter:card" content="summary">
<meta name="referrer" content="no-referrer">
<meta http-equiv="refresh" content="0; url={{.Target}}">
</head>
<body>
<p><a href="{{.Target}}" rel="noreferrer">Get Plain</a></p>
</body>
</html>
`))

var plainHost = regexp.MustCompile(`^[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])?(:[0-9]{1,5})?$`)

// getPlain is GET /get, served the same on every host of the service
// (plainbrowser.com and the API host): a tiny page with Plain's Open Graph
// tags and an immediate redirect to PLAIN_GET_URL (meta refresh 0 plus a
// plain link). No cookie, no script, nothing read from the request but the
// host for the image's absolute URL. The request log's one line (route,
// status, duration) is the request count and the only trace.
func (a *App) getPlain(w http.ResponseWriter, r *http.Request) {
	image := "/get/plain.png"
	if host := strings.ToLower(r.Host); plainHost.MatchString(host) {
		image = "https://" + host + image
	}
	var buf bytes.Buffer
	if err := getPage.Execute(&buf, struct{ Image, Target string }{image, a.cfg.GetURL}); err != nil {
		httpx.WriteError(w, r, err)
		return
	}
	h := w.Header()
	h.Set("Content-Type", "text/html; charset=utf-8")
	h.Set("Cache-Control", "public, max-age=300")
	h.Set("Referrer-Policy", "no-referrer")
	h.Set("X-Content-Type-Options", "nosniff")
	h.Set("Content-Security-Policy", "default-src 'none'; img-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(buf.Bytes())
}

func (a *App) getImage(w http.ResponseWriter, _ *http.Request) {
	h := w.Header()
	h.Set("Content-Type", "image/png")
	h.Set("Cache-Control", "public, max-age=86400")
	h.Set("X-Content-Type-Options", "nosniff")
	_, _ = w.Write(plainImage)
}
