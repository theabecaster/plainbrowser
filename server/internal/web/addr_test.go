package web

import (
	"io"
	"log/slog"
	"net/http"
	"time"

	"plainbrowser.com/server/internal/httpx"
)

// testAddr wraps the site in the server's request middleware, which is
// what gives a request its client address.
func testAddr(s *Site) http.Handler {
	mw := &httpx.Middleware{Log: slog.New(slog.NewJSONHandler(io.Discard, nil)), Now: time.Now}
	return mw.Wrap(s)
}
