package packages

import (
	"net/url"
	"strings"
)

// carrierDomains are each carrier's own domains (owner, 2026-12-18: a user
// never gets an aggregator's link; AfterShip is the status source only). A
// tracking_url is answered only when its host is one of its carrier's
// domains or under one; otherwise it is left out and the app builds the
// carrier's page itself.
var carrierDomains = map[string][]string{
	"ups":        {"ups.com"},
	"usps":       {"usps.com"},
	"fedex":      {"fedex.com"},
	"dhl":        {"dhl.com"},
	"amazon":     {"amazon.com", "amazon.es", "amazon.com.mx", "amazon.ca"},
	"correos":    {"correos.es"},
	"correosMX":  {"correosdemexico.gob.mx"},
	"estafeta":   {"estafeta.com"},
	"canadaPost": {"canadapost-postescanada.ca", "canadapost.ca"},
}

// carrierURL answers raw when it is an https link on carrier's own domain,
// with no user info and no port, else "".
func carrierURL(carrier, raw string) string {
	domains := carrierDomains[carrier]
	if raw == "" || len(raw) > 2048 || len(domains) == 0 {
		return ""
	}
	u, err := url.Parse(raw)
	if err != nil || u.Scheme != "https" || u.User != nil || u.Port() != "" || u.Host == "" {
		return ""
	}
	host := strings.ToLower(u.Hostname())
	for _, d := range domains {
		if host == d || strings.HasSuffix(host, "."+d) {
			return raw
		}
	}
	return ""
}
