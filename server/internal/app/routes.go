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
	return mux
}
