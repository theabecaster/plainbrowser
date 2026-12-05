package app

import (
	"net/http"

	"plainbrowser.com/server/internal/httpx"
)

// routes builds the API mux. Every pattern names its method, so the log's
// route is the template and never the raw path.
func (a *App) routes() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/", httpx.NotFound)
	if a.cfg.GetURL != "" {
		mux.HandleFunc("GET /get", a.getPlain)
	}
	return mux
}

// getPlain is GET /get: a 302 to the configured download link. It sets no
// cookie and reads nothing from the request; the request log's one line
// (route, status, duration) is the only trace, which is the request count.
func (a *App) getPlain(w http.ResponseWriter, _ *http.Request) {
	h := w.Header()
	h.Set("Location", a.cfg.GetURL)
	h.Set("Cache-Control", "no-store")
	h.Set("Referrer-Policy", "no-referrer")
	w.WriteHeader(http.StatusFound)
}
